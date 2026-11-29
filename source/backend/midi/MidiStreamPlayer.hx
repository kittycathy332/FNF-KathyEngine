package backend.midi;

import haxe.io.Bytes;
import backend.soundfont.Sf2Bank;
import flixel.FlxG;

#if lime_openal
import lime.media.openal.AL;
import lime.media.openal.ALBuffer;
import lime.media.openal.ALC;
import lime.media.openal.ALContext;
import lime.media.openal.ALSource;
import lime.utils.UInt8Array;
import sys.thread.Mutex;
import sys.thread.Semaphore;
import sys.thread.Thread;
#end

#if (js && html5)
import js.html.audio.AudioBufferSourceNode;
import js.html.audio.AudioContext;
import js.html.audio.GainNode;
#end

#if !(lime_openal || (js && html5))
import lime.media.AudioBuffer;
import openfl.media.Sound;
import openfl.media.SoundChannel;
#end

/**
 *  实时流式 MIDI 播放器。
 *
 *  不再一次性渲染整首曲子，而是用 MidiStream 按小块产出 PCM：
 *  - 桌面 / Android：OpenAL 缓冲队列 + 独立音频线程持续补充 buffer，主线程卡顿不影响发声
 *  - HTML5：Web Audio 提前调度 2 秒 chunk，浏览器音频线程负责播放
 *  - 其它目标：降级为一次性渲染（仍能播放，但不是实时）
 */
class MidiStreamPlayer
{
	static inline var CHUNK_SAMPLES = 2048;   // ~93ms @22050Hz
	static inline var BUFFER_COUNT = 6;       // 约 0.55s 缓冲深度

	public var stream:MidiStream;
	public var playing:Bool = false;
	/** 暂停位置（秒）；-1 表示不在暂停状态 */
	var pausedAt:Float = -1;
	public var sampleRate:Int;
	public var fileName:String = "untitled.mid";

	public var progress(get, never):Float;
	public var position(get, never):Float;
	public var duration(get, never):Float;
	public var finished(get, never):Bool;
	public var activeVoices(get, never):Int;
	public var voiceLimit(get, never):Int;
	/** 实际生效的声部上限（采样器模式下会被硬上限压住） */
	public var effectiveVoiceLimit(get, never):Int;
	public var unlimitedVoices(get, set):Bool;
	public var autoGain(get, set):Bool;
	public var workerCount(get, never):Int;
	public var activeWorkers(get, never):Int;

	/**
	 *  采样器音色库。
	 *  设置后走 SoundFont 采样合成；置 null 退回内置波形合成。
	 *  必须在 seek / play 之前设置，播放中切换不保证声部一致。
	 */
	public var bank(get, set):Sf2Bank;
	/** 音色库名称，未加载时为空串 */
	public var bankName(get, never):String;
	/** 是否正在使用采样器 */
	public var useSampler(get, never):Bool;

	// ---- 转发自 stream 的统计指标（UI 面板用）----
	public var totalNotes(get, never):Int;
	public var playedNotes(get, never):Int;
	public var notesPerSecond(get, never):Float;
	public var beat(get, never):Float;
	public var totalBeats(get, never):Float;
	public var bpm(get, never):Float;
	public var peakVoices(get, never):Int;
	public var releasedVoices(get, never):Int;
	public var lastRenderMs(get, never):Float;
	public var avgRenderMs(get, never):Float;
	public var renderCalls(get, never):Int;
	public var parallelHits(get, never):Int;
	public var format(get, never):Int;
	public var tracks(get, never):Int;
	public var division(get, never):Int;
	public var eventCount(get, never):Int;
	/** OpenAL 当前已排队的缓冲数（音频线程更新） */
	public var bufferDepth(get, never):Int;
	/** 单块渲染对应的音频时长（毫秒），用来判断实时余量 */
	public var chunkMs(get, never):Float;
	/** 采样器当前使用的 worker 数（0 = 串行渲染） */
	public var samplerWorkers(get, never):Int;
	/** 采样器走并行渲染的块数占比（0..100） */
	public var samplerParallelPercent(get, never):Int;

	function get_samplerParallelPercent():Int
	{
		#if cpp
		if (stream.sampler == null)
			return 0;
		var p = stream.sampler.parallelBlocks;
		var s = stream.sampler.serialBlocks;
		return (p + s) > 0 ? Std.int(p * 100 / (p + s)) : 0;
		#else
		return 0;
		#end
	}

	function get_samplerWorkers():Int
	{
		#if cpp
		return stream.sampler != null ? stream.sampler.activeWorkers : 0;
		#else
		return 0;
		#end
	}

	function get_chunkMs():Float
	{
		return CHUNK_SAMPLES * 1000.0 / sampleRate;
	}

	var song:MidiSong;

	#if lime_openal
	var source:ALSource = null;
	var buffers:Array<ALBuffer> = null;
	var alContext:ALContext = null;
	var audioThread:Thread = null;
	var controlLock = new Mutex();
	var stopRequested:Bool = false;
	var audioThreadExited:Semaphore = null;
	var audioThreadRunning:Bool = false;
	/** 已排队缓冲数；音频线程写、UI 读，单 Int 读写在 cpp 下原子 */
	var queuedBuffers:Int = 0;
	/** 目标增益，主线程每帧写入，音频线程在 pump 中应用到 source（避免主线程碰 AL 对象） */
	var targetGain:Float = 1.0;
	/** 已应用的增益，避免每帧重复调 AL 设置 */
	var appliedGain:Float = -1.0;
	#end

	#if (js && html5)
	var audioCtx:AudioContext = null;
	var nextTime:Float = 0;
	var scheduled:Array<{node:AudioBufferSourceNode, end:Float}> = [];
	/** 全局增益节点：所有 chunk 连到这里，音量变化只需改它的 gain.value */
	var masterGain:GainNode = null;
	#end

	#if !(lime_openal || (js && html5))
	var channel:SoundChannel = null;
	var fallbackSound:Sound = null;
	var fallbackStartMs:Float = 0;
	#end

	public function new(?song:MidiSong, ?sampleRate:Int = 22050, ?compactStream:MidiStream)
	{
		this.sampleRate = sampleRate < 8000 ? 8000 : sampleRate;
		if (compactStream != null)
		{
			this.song = null;
			stream = compactStream;
		}
		else
		{
			if (song == null)
				throw "MIDI: 没有可播放的事件";
			this.song = song;
			stream = new MidiStream(song, this.sampleRate);
		}
	}

	/**
	 * 从字节创建播放器。
	 * 走播放专用的紧凑解析路径：不创建 879 万个 MidiEvent/MidiMessage 对象，
	 * 也不会在 MidiStream 里复制第二份，大型黑乐谱（4.3K）才不会内存耗尽。
	 */
	public static function fromBytes(bytes:Bytes, ?sampleRate:Int = 22050, ?name:String):MidiStreamPlayer
	{
		var rate = sampleRate < 8000 ? 8000 : sampleRate;
		var compact = MidiParser.parseForPlayback(bytes, rate);
		var stream = MidiStream.fromCompact(compact, rate);
		var player = new MidiStreamPlayer(null, rate, stream);
		if (name != null && name.length > 0)
			player.fileName = name;
		return player;
	}

	#if !(lime_openal || (js && html5))
	/** fallback 平台：把 stream 全量渲染成 WAV（含 44 字节头） */
	function renderStreamToWav():Bytes
	{
		stream.seek(0);
		var pcm = new haxe.io.BytesOutput();
		var guard = 0;
		while (!stream.finished && guard++ < 100000)
		{
			var chunk = stream.renderChunk(4096);
			if (chunk.length == 0)
				break;
			pcm.writeBytes(chunk);
		}
		var data = pcm.getBytes();
		var out = Bytes.alloc(44 + data.length);
		var pos = 0;
		function putStr(s:String):Void { for (i in 0...s.length) out.set(pos++, s.charCodeAt(i)); }
		function put32(v:Int):Void { out.set(pos++, v & 0xFF); out.set(pos++, (v >> 8) & 0xFF); out.set(pos++, (v >> 16) & 0xFF); out.set(pos++, (v >> 24) & 0xFF); }
		function put16(v:Int):Void { out.set(pos++, v & 0xFF); out.set(pos++, (v >> 8) & 0xFF); }
		putStr("RIFF"); put32(36 + data.length); putStr("WAVE");
		putStr("fmt "); put32(16); put16(1); put16(2);
		put32(sampleRate); put32(sampleRate * 4); put16(4); put16(16);
		putStr("data"); put32(data.length);
		for (i in 0...data.length) out.set(pos++, data.get(i));
		stream.seek(0);
		return out;
	}
	#end

	inline function get_progress():Float
	{
		return stream.durationSamples > 0
			? Math.min(1.0, stream.position / stream.durationSamples)
			: 0;
	}

	inline function get_position():Float
	{
		return stream.position / sampleRate;
	}

	inline function get_duration():Float
	{
		return stream.durationSamples / sampleRate;
	}

	inline function get_finished():Bool
	{
		return stream.finished;
	}

	inline function get_activeVoices():Int
	{
		return stream.activeVoices;
	}

	inline function get_voiceLimit():Int
	{
		return stream.voiceLimit;
	}

	inline function get_effectiveVoiceLimit():Int
	{
		return stream.effectiveVoiceLimit;
	}

	inline function get_unlimitedVoices():Bool
	{
		return !stream.adaptiveVoices;
	}

	inline function set_unlimitedVoices(value:Bool):Bool
	{
		stream.adaptiveVoices = !value;
		if (value)
			stream.voiceLimit = MidiSynth.MAX_VOICES;
		return value;
	}

	inline function get_autoGain():Bool
	{
		return stream.autoGain;
	}

	inline function set_autoGain(value:Bool):Bool
	{
		stream.autoGain = value;
		return value;
	}

	inline function get_workerCount():Int	{
		#if cpp
		return stream.workerCount;
		#else
		return 1;
		#end
	}

	inline function get_activeWorkers():Int
	{
		#if cpp
		return stream.activeWorkers;
		#else
		return 0;
		#end
	}

	inline function get_totalNotes():Int { return stream.totalNotes; }
	inline function get_playedNotes():Int { return stream.playedNotes; }
	inline function get_notesPerSecond():Float { return stream.notesPerSecond; }
	inline function get_beat():Float { return stream.beat; }
	inline function get_totalBeats():Float { return stream.totalBeats; }
	inline function get_bpm():Float { return stream.bpm; }
	inline function get_peakVoices():Int { return stream.peakVoices; }
	inline function get_releasedVoices():Int { return stream.releasedVoices; }
	inline function get_lastRenderMs():Float { return stream.lastRenderMs; }
	inline function get_avgRenderMs():Float { return stream.avgRenderMs; }
	inline function get_renderCalls():Int { return stream.renderCalls; }
	inline function get_parallelHits():Int { return stream.parallelHits; }
	inline function get_format():Int { return stream.format; }
	inline function get_tracks():Int { return stream.tracks; }
	inline function get_division():Int { return stream.division; }
	inline function get_eventCount():Int { return stream.eventCount; }

	inline function get_bank():Sf2Bank { return stream.bank; }

	function set_bank(value:Sf2Bank):Sf2Bank
	{
		stream.bank = value;
		return value;
	}

	inline function get_bankName():String
	{
		var b = stream.bank;
		return b == null ? "" : b.info.name;
	}

	inline function get_useSampler():Bool { return stream.useSampler; }

	inline function get_bufferDepth():Int
	{
		#if lime_openal
		return queuedBuffers;
		#elseif (js && html5)
		return scheduled.length;
		#else
		return 0;
		#end
	}

	public function play():Void
	{
		if (playing)
			return;
		#if lime_openal
		playOpenAL();
		#elseif (js && html5)
		playWebAudio();
		#else
		if (fallbackSound == null)
		{
			// 紧凑路径下 song 为 null：直接从 stream 逐块渲染拼成 WAV
			var wav = song != null ? MidiSynth.render(song, sampleRate) : renderStreamToWav();
			fallbackSound = Sound.fromAudioBuffer(AudioBuffer.fromBytes(wav));
		}
		channel = fallbackSound.play(fallbackStartMs);
		channel.volume = FlxG.sound.volume * FlxG.sound.music.volume;
		playing = true;
		#end
	}

	/** 跳转到指定秒数；正在播放时会停下并从新位置重启音频。 */
	public function seek(time:Float):Void
	{
		var wasPlaying = playing;
		stop();
		stream.seek(Std.int(Math.max(0, time) * sampleRate));
		#if !(lime_openal || (js && html5))
		fallbackStartMs = Math.max(0, time) * 1000;
		#end
		if (wasPlaying)
			play();
	}

	/** 是否处于暂停状态 */
	public var paused(get, never):Bool;

	inline function get_paused():Bool
	{
		return pausedAt >= 0;
	}

	/**
	 *  暂停：直接停掉音频输出，记住当前位置。
	 *
	 *  和拖动进度条走同一条路径（停止 + 重新定位），三种后端行为一致；
	 *  恢复时声部会从该位置重建，停顿时正在衰减的音符不会带着尾巴继续。
	 */
	public function pause():Void
	{
		if (!playing)
			return;
		var at = position;
		stop();
		pausedAt = at;
	}

	/** 从暂停位置继续 */
	public function resume():Void
	{
		if (pausedAt < 0)
			return;
		var at = pausedAt;
		pausedAt = -1;
		stream.seek(Std.int(at * sampleRate));
		#if !(lime_openal || (js && html5))
		fallbackStartMs = at * 1000;
		#end
		play();
	}

	public function dispose():Void
	{
		stop();
		#if cpp
		stream.dispose();
		#end
	}

	public function update():Void
	{
		if (!playing)
			return;

		// 跟随游戏音量：总音量 × 音乐音量（MIDI 属于音乐）
		var g = FlxG.sound.volume * FlxG.sound.music.volume;
		if (g < 0) g = 0;
		else if (g > 1) g = 1;

		#if lime_openal
		// 只写目标值，真正应用交给音频线程（context 归属在该线程）
		targetGain = g;
		#elseif (js && html5)
		if (masterGain != null)
			masterGain.gain.value = g;
		pumpWebAudio();
		#else
		if (channel != null)
			channel.volume = g;
		#end
	}

	public function stop():Void
	{
		#if lime_openal
		// 先请求停止，再用信号量等音频线程真正退出。
		// 不能用固定 sleep：音频线程可能正在 renderChunk（尤其是并行路径）中，
		// 30ms 不够它检查到标志，主线程就删除 AL 对象 → use-after-free。
		controlLock.acquire();
		var sem = audioThreadExited;
		var hadThread = audioThread != null;
		stopRequested = true;
		controlLock.release();

		if (hadThread && sem != null)
			sem.acquire(); // 音频线程退出前 release，确保它不再触碰 source/buffers

		audioThread = null;
		audioThreadExited = null;
		audioThreadRunning = false;

		// 只操作 source/buffer，绝不销毁 context 或 device
		var mainContext:ALContext = ALC.getCurrentContext();
		if (alContext != null)
			ALC.makeContextCurrent(alContext);

		if (source != null)
		{
			AL.sourceStop(source);
			AL.deleteSources([source]);
			source = null;
		}
		if (buffers != null)
		{
			AL.deleteBuffers(buffers);
			buffers = null;
		}

		// 恢复主线程原本的 context（不置 null，避免全局音频失去上下文）
		if (mainContext != null)
			ALC.makeContextCurrent(mainContext);
		alContext = null;
		#elseif (js && html5)
		for (item in scheduled)
		{
			try { item.node.stop(); } catch (e:Dynamic) {}
		}
		scheduled = [];
		#else
		if (channel != null)
		{
			channel.stop();
			channel = null;
		}
		#end
		playing = false;
		pausedAt = -1;
	}

	#if lime_openal
	function playOpenAL():Void
	{
		// 复用 Lime/FlxG.sound 的全局 context，绝不创建或销毁 device
		alContext = ALC.getCurrentContext();
		if (alContext == null)
			throw "MIDI: OpenAL context 不可用";
		ALC.makeContextCurrent(alContext);

		var sources = AL.genSources(1);
		if (sources == null || sources.length == 0 || sources[0] == null)
			throw "MIDI: 无法创建 OpenAL source";
		source = sources[0];

		// 初始增益设为当前游戏音量，避免首帧响度不对
		targetGain = FlxG.sound.volume * FlxG.sound.music.volume;
		if (targetGain < 0) targetGain = 0;
		else if (targetGain > 1) targetGain = 1;
		AL.sourcef(source, AL.GAIN, targetGain);
		appliedGain = targetGain;

		buffers = AL.genBuffers(BUFFER_COUNT);
		if (buffers == null || buffers.length == 0)
			throw "MIDI: 无法创建 OpenAL buffer";
		var filled = 0;
		for (buffer in buffers)
		{
			if (!fillBuffer(buffer))
				break;
			filled++;
		}
		if (filled == 0)
		{
			stop();
			return;
		}

		AL.sourceQueueBuffers(source, filled, buffers.slice(0, filled));
		AL.sourcePlay(source);
		playing = true;

		// 音频上下文是线程局部的，把全局 context 交给音频线程绑定
		controlLock.acquire();
		stopRequested = false;
		audioThreadRunning = true;
		audioThreadExited = new Semaphore(0);
		controlLock.release();
		audioThread = Thread.create(function() audioThreadLoop(alContext));
	}

	function audioThreadLoop(ctx:ALContext):Void
	{
		if (ctx != null)
			ALC.makeContextCurrent(ctx);

		while (true)
		{
			controlLock.acquire();
			var shouldStop = stopRequested;
			controlLock.release();
			if (shouldStop)
				break;

			pumpOpenAL();
			Sys.sleep(0.01);
		}

		if (ctx != null)
			ALC.makeContextCurrent(null);

		// 通知主线程：本线程已彻底退出，可以安全回收 AL 对象
		controlLock.acquire();
		audioThreadRunning = false;
		controlLock.release();
		if (audioThreadExited != null)
			audioThreadExited.release();
	}

	function fillBuffer(buffer:ALBuffer):Bool
	{
		var bytes = stream.renderChunk(CHUNK_SAMPLES);
		if (bytes.length == 0)
			return false;

		var view = new UInt8Array(bytes.length);
		for (i in 0...bytes.length)
			view[i] = bytes.get(i);
		AL.bufferData(buffer, AL.FORMAT_STEREO16, view, view.length, sampleRate);
		return true;
	}

	function pumpOpenAL():Void
	{
		if (source == null)
			return;
		// 应用主线程写入的目标音量（gain 属于该 source，context 已在本线程绑定）
		if (Math.abs(targetGain - appliedGain) > 0.001)
		{
			AL.sourcef(source, AL.GAIN, targetGain);
			appliedGain = targetGain;
		}
		queuedBuffers = cast AL.getSourcei(source, AL.BUFFERS_QUEUED);
		var processed:Int = cast AL.getSourcei(source, AL.BUFFERS_PROCESSED);
		while (processed > 0)
		{
			var freed = AL.sourceUnqueueBuffers(source, 1);
			if (freed.length == 0)
				break;
			if (!fillBuffer(freed[0]))
			{
				processed = 0;
				break;
			}
			AL.sourceQueueBuffers(source, 1, [freed[0]]);
			processed--;
		}

		var state:Int = cast AL.getSourcei(source, AL.SOURCE_STATE);
		if (state == AL.STOPPED)
		{
			if (stream.finished)
			{
				// 音频线程内部不能调用 stop()：stop() 会等 audioThreadExited，
				// 而那个信号量要等本线程退出才 release → 自我死锁。
				// 就地回收（当前线程已绑定 ctx），再置停止标志让循环退出。
				AL.sourceStop(source);
				AL.deleteSources([source]);
				source = null;
				AL.deleteBuffers(buffers);
				buffers = null;
				playing = false;
				controlLock.acquire();
				stopRequested = true;
				controlLock.release();
			}
			else
				AL.sourcePlay(source);
		}
	}
	#end

	#if (js && html5)
	function playWebAudio():Void
	{
		if (audioCtx == null)
			audioCtx = new AudioContext();
		if (masterGain == null)
		{
			masterGain = audioCtx.createGain();
			masterGain.connect(audioCtx.destination);
		}
		masterGain.gain.value = FlxG.sound.volume * FlxG.sound.music.volume;
		nextTime = audioCtx.currentTime + 0.08;
		playing = true;
		pumpWebAudio();
	}

	function pumpWebAudio():Void
	{
		if (audioCtx == null)
			return;

		// 清掉已经播完的节点引用，避免数组无限增长
		while (scheduled.length > 0 && scheduled[0].end < audioCtx.currentTime)
			scheduled.shift();

		while (playing && !stream.finished && nextTime < audioCtx.currentTime + 2.0)
		{
			var bytes = stream.renderChunk(CHUNK_SAMPLES);
			if (bytes.length == 0)
				break;

			var buffer = audioCtx.createBuffer(2, CHUNK_SAMPLES, sampleRate);
			var left = buffer.getChannelData(0);
			var right = buffer.getChannelData(1);
			for (i in 0...CHUNK_SAMPLES)
			{
				var l = bytes.get(i * 4) | (bytes.get(i * 4 + 1) << 8);
				if (l >= 32768)
					l -= 65536;
				var r = bytes.get(i * 4 + 2) | (bytes.get(i * 4 + 3) << 8);
				if (r >= 32768)
					r -= 65536;
				left[i] = l / 32768.0;
				right[i] = r / 32768.0;
			}

			var node = audioCtx.createBufferSource();
			node.buffer = buffer;
			node.connect(masterGain != null ? masterGain : audioCtx.destination);
			node.start(nextTime);
			var chunkEnd = nextTime + CHUNK_SAMPLES / sampleRate;
			scheduled.push({node: node, end: chunkEnd});
			nextTime = chunkEnd;
		}
	}
	#end
}

package backend.midi;

import haxe.io.Bytes;
import backend.soundfont.Sf2Bank;
import backend.soundfont.Sf2Synth;
#if cpp
import sys.thread.Deque;
import sys.thread.Semaphore;
import sys.thread.Thread;
#end

/**
 *  流式（实时）MIDI 合成核心。
 *
 *  与 MidiSynth.render() 的区别：这里不一次性生成整首曲子，而是每次只产出
 *  一小段 PCM，由调用方喂给音频后端。播放端可以边播边算，启动延迟低，
 *  内存占用恒定，也不再需要几十 MB 的完整 WAV。
 *
 *  音色/包络与 MidiSynth 完全一致（共用 MidiSynth 的 voice 计算）。
 */
class MidiStream
{
	public static inline var SCOPE_SIZE:Int = 512;

	/** 已经产出的采样点数量 */
	public var position:Int = 0;

	/** 当前活跃声部数（UI 状态显示用） */
	public var activeVoices(get, never):Int;

	// ---- 统计指标（UI 面板用）----
	public var totalNotes(get, never):Int;          /**< MIDI 文件 NoteOn 总数 */
	public var playedNotes(get, never):Int;         /**< 已经过的 NoteOn 数 */
	public var notesPerSecond(get, never):Float;    /**< 最近 1 秒窗口的 NPS */
	public var beat(get, never):Float;              /**< 当前 beat（四分音符为 1） */
	public var totalBeats(get, never):Float;        /**< 全曲 beat 总数 */
	public var bpm(get, never):Float;               /**< 当前 tempo 对应的 BPM */
	public var peakVoices(get, never):Int;          /**< 活跃声部峰值 */
	public var releasedVoices(get, never):Int;      /**< 累计回收声部数 */
	public var lastRenderMs(get, never):Float;      /**< 最近一块渲染耗时 ms */
	public var avgRenderMs(get, never):Float;       /**< 渲染耗时滑动平均 ms */
	public var renderCalls(get, never):Int;         /**< 累计渲染块数 */
	public var parallelHits(get, never):Int;        /**< 走并行路径的块数 */
	public var format(get, never):Int;              /**< SMF format */
	public var tracks(get, never):Int;              /**< 轨道数 */
	public var division(get, never):Int;            /**< ticks per quarter */
	public var eventCount(get, never):Int;          /**< 解析后事件总数 */

	/** 最近 SCOPE_SIZE 个采样点的环形缓冲， oldest -> newest */
	public var scopeLength:Int = 0;

	/**
	 *  频谱可视化用的环形缓冲：最近 ANALYSIS_SIZE 个采样点（单声道混合）。
	 *  示波器只留 512 点，做 FFT 分辨率太低（22050Hz 下只有 43Hz/格），
	 *  所以另外留一段更长的窗口，只给柱状可视化用。
	 */
	public static inline var ANALYSIS_SIZE:Int = 2048;

	/** 分析缓冲里已经填入的采样点数（不足 ANALYSIS_SIZE 时前面补 0） */
	public var analysisFilled:Int = 0;

	var analysisBuf:Array<Float>;
	var analysisCursor:Int = 0;

	/** 把最近 len 个采样点按时间顺序复制到 dst（不足部分为 0） */
	public function copyLatest(dst:Array<Float>, len:Int):Void
	{
		if (len > ANALYSIS_SIZE)
			len = ANALYSIS_SIZE;
		var start = analysisCursor - len;
		while (start < 0)
			start += ANALYSIS_SIZE;
		for (i in 0...len)
			dst[i] = analysisBuf[(start + i) % ANALYSIS_SIZE];
	}

	var scope:Array<Float>;
	var scopeCursor:Int = 0;

	/** 全部事件结束（含尾音衰减）后的采样点数量 */
	public var durationSamples:Int = 0;

	public var finished:Bool = false;
	public var sampleRate:Int;

	/** 根据实测渲染耗时动态调整；关闭后保留全部声部（可能卡顿） */
	public var adaptiveVoices:Bool = true;

	/**
	 * 自动增益：按声部数衰减音量以防叠音削波。
	 * 默认关闭——固定增益下高 NPS 段落响度稳定，仅在超出 ±1 时硬限幅。
	 * 开启后恢复旧的 0.32/(1+n*0.02) 曲线（声部越多声音越小）。
	 */
	public var autoGain:Bool = false;
	/** 固定增益系数（autoGain 关闭时使用） */
	public var fixedGain:Float = 0.32;

	/** 当前声部上限；无上限模式下为 MAX_VOICES */
	public var voiceLimit:Int = MidiSynth.MAX_VOICES;

	/**
	 *  采样器模式在“自适应”下的声部硬上限（防爆，不是目标值）。
	 *
	 *  采样声部每个都要做包络 + 双二阶滤波 + 插值，成本是波形声部的十几倍，
	 *  自适应又在每块按实测耗时往上加，所以给一个天花板避免它一路涨到不实时。
	 *  选“无限制”时这个限制完全不生效——那是用户显式接管，按真正无上限跑。
	 */
	public var samplerVoiceCeiling:Int = 1024;

	/** 实际生效的声部上限（自适应模式下会被 samplerVoiceCeiling 压住，UI 应显示这个值） */
	public var effectiveVoiceLimit(get, never):Int;

	function get_effectiveVoiceLimit():Int
	{
		// 只有自适应模式才套硬上限；“无限制”就是真的不限，声部全由内存和 CPU 决定
		if (sampler != null && adaptiveVoices && voiceLimit > samplerVoiceCeiling)
			return samplerVoiceCeiling;
		return voiceLimit;
	}

	/**
	 *  采样器音色库。设置了 bank 就走 SoundFont 采样合成，
	 *  为 null 时退回内置的波形合成（MidiSynth）。
	 *  两条路径互斥：采样声部是有状态的，不能像纯函数那样并行渲染。
	 */
	public var bank(get, set):Sf2Bank;

	/** 当前的采样合成器；bank 为 null 时也是 null */
	public var sampler(default, null):Sf2Synth = null;

	/** 是否处于采样器模式 */
	public var useSampler(get, never):Bool;

	var soundBank:Sf2Bank = null;

	inline function get_bank():Sf2Bank
	{
		return soundBank;
	}

	function set_bank(value:Sf2Bank):Sf2Bank
	{
		soundBank = value;
		#if cpp
		if (sampler != null)
			sampler.disposeWorkers();
		#end
		sampler = value == null ? null : new Sf2Synth(value, sampleRate);
		if (sampler != null)
			sampler.voiceLimit = get_effectiveVoiceLimit();
		return value;
	}

	inline function get_useSampler():Bool
	{
		return sampler != null;
	}

	/** 紧凑事件源：从 MidiEventStream 直接引用（零复制），或与旧路径共用的数组 */
	var eventSamples:Array<Int> = [];
	var eventPacked:Array<Int> = [];
	var eventsLen:Int = 0;
	var eventIndex:Int = 0;
	var lastEventSample:Int = 0;

	// ---- 统计内部状态 ----
	var songFormat:Int = 0;
	var songTracks:Int = 0;
	var songDivision:Int = 480;
	var songEventCount:Int = 0;
	var totalNoteCount:Int = 0;
	var playedNoteCount:Int = 0;
	var peakVoiceCount:Int = 0;
	var releasedVoiceCount:Int = 0;
	var renderCallCount:Int = 0;
	var parallelHitCount:Int = 0;
	var lastRenderTimeMs:Float = 0;
	var avgRenderTimeMs:Float = 0;
	var totalBeatsValue:Float = 0;
	/** tempo 变化点：sample / beat / 每拍微秒数，用于求当前 BPM 与 beat */
	var tempoPoints:Array<TempoPoint> = [];
	/**
	 * NPS 滑动窗口：记录 NoteOn 的采样位置（单调递增），noteHead 指向最近 1 秒窗口起点。
	 * 不做固定容量截断——高 NPS 黑乐谱一秒内可能有上万音符，截断会让 NPS 虚低封顶。
	 * 过期项用 head 惰性跳过，head 堆积过多时才 splice 压缩，内存保持有界。
	 */
	var noteTimes:Array<Int> = [];
	var noteHead:Int = 0;
	/** 当前 1 秒窗口内的音符数，由 advanceNoteWindow 增量维护，供每帧 O(1) 读取 */
	var npsWindowCount:Int = 0;

	var voices:Array<MidiVoice> = [];
	/** (channel<<7|note) -> 当前活跃 voice，避免同音查找的 O(n) 全扫描 */
	var activeByKey:Map<Int, MidiVoice> = new Map();
	var programs:Array<Int> = [];
	var volumes:Array<Float> = [];
	var bends:Array<Float> = [];
	var noiseSeed:Int = 0x1F123BB5;

	#if cpp
	/**
	 * 并行渲染的 worker 数，强制跟随系统逻辑核心数（由 detectCoreCount 读取）。
	 * 线程仍是惰性创建的：普通 MIDI（低于 parallelMinVoices）不开线程、零开销；
	 * 高声部黑乐谱才按核心数铺开，把 CPU 吃满。
	 */
	public var workerCount:Int = 4;

	/** 当前实际存在的 worker 线程数（惰性创建，0 表示从未启用并行） */
	public var activeWorkers(get, never):Int;

	var jobs:Deque<MidiRenderJob> = null;
	var workers:Array<Thread> = null;
	var doneSem:Semaphore = null;
	var exitSem:Semaphore = null;
	var disposed:Bool = false;

	/** 声部少于这个数时走顺序路径，避免线程派发开销让普通 MIDI 变卡顿 */
	public var parallelMinVoices:Int = 128;
	#end

	/**
	 * 旧构造（兼容离线 render / 小文件）：从 MidiSong 的对象事件建紧凑数组。
	 * 大型文件请走 fromCompact()，避免对象数组带来的内存翻倍。
	 */
	public function new(?song:MidiSong, ?sampleRate:Int = 22050, ?compact:MidiEventStream)
	{
		this.sampleRate = sampleRate < 8000 ? 8000 : sampleRate;
		MidiSynth.ensureSineTable();

		if (compact != null)
		{
			// 播放专用：直接引用紧凑数组，零复制
			eventSamples = compact.samples;
			eventPacked = compact.packed;
			eventsLen = compact.count;
			songFormat = compact.format;
			songTracks = compact.tracks;
			songDivision = compact.division > 0 ? compact.division : 480;
			songEventCount = compact.count;
			totalNoteCount = compact.totalNotes;
			durationSamples = compact.durationSamples;
			lastEventSample = compact.durationSamples - MidiSynth.RELEASE_SAMPLES;
			tempoPoints = [];
			for (i in 0...compact.tempoSamples.length)
				tempoPoints.push({
					sample: compact.tempoSamples[i],
					beat: compact.tempoBeats[i],
					micros: compact.tempoMicros[i]
				});
			if (compact.tempoSamples.length > 0)
			{
				var last = compact.tempoSamples.length - 1;
				var micros = compact.tempoMicros[last];
				var secs = (durationSamples - compact.tempoSamples[last]) / this.sampleRate;
				totalBeatsValue = compact.tempoBeats[last] + secs * (1000000.0 / micros);
			}
			initCommon();
			return;
		}

		if (song == null || song.events == null)
			throw "MIDI: 没有可播放的事件";

		songFormat = song.format;
		songTracks = song.tracks;
		songDivision = song.division > 0 ? song.division : 480;
		songEventCount = song.events.length;

		var tempo = 500000;
		var lastTick = 0;
		var timeSec = 0.0;
		var beat = 0.0;
		tempoPoints = [{sample: 0, beat: 0.0, micros: 500000}];

		for (e in song.events)
		{
			if (e.tick > lastTick)
			{
				var dBeat = (e.tick - lastTick) / songDivision;
				timeSec += dBeat * (tempo / 1000000.0);
				beat += dBeat;
				lastTick = e.tick;
			}
			var sample = Std.int(timeSec * this.sampleRate);
			eventSamples.push(sample);
			eventPacked.push(packFromMessage(e.message));
			if (sample > lastEventSample)
				lastEventSample = sample;

			switch (e.message)
			{
				case Tempo(t):
					tempo = t > 0 ? t : 500000;
					tempoPoints.push({sample: sample, beat: beat, micros: tempo});
				case NoteOn(_, _, v):
					if (v > 0)
						totalNoteCount++;
				default:
			}
		}
		eventsLen = eventSamples.length;

		durationSamples = lastEventSample + MidiSynth.RELEASE_SAMPLES;
		totalBeatsValue = beat;
		initCommon();
	}

	/** 播放专用工厂：直接引用 MidiEventStream 的紧凑数组，零复制 */
	public static function fromCompact(compact:MidiEventStream, sampleRate:Int):MidiStream
	{
		return new MidiStream(null, sampleRate, compact);
	}

	/** 两种构造共用的初始化（scope / 通道状态 / worker） */
	function initCommon():Void
	{
		scope = new Array<Float>();
		for (i in 0...SCOPE_SIZE)
			scope.push(0.0);
		analysisBuf = new Array<Float>();
		for (i in 0...ANALYSIS_SIZE)
			analysisBuf.push(0.0);
		for (i in 0...16)
		{
			programs.push(0);
			volumes.push(1.0);
			bends.push(1.0);
		}
		#if cpp
		workerCount = detectCoreCount();
		#end
	}

	/** 把打包的整数还原成消息（短命对象，每块仅几百个，GC 可快速回收） */
	static inline function decodeMessage(p:Int):MidiMessage
	{
		var type = MidiEventStream.type(p);
		var ch = MidiEventStream.channel(p);
		var d1 = MidiEventStream.data1(p);
		var d2 = MidiEventStream.data2(p);
		return switch (type)
		{
			case MidiEventStream.NOTE_ON: NoteOn(ch, d1, d2);
			case MidiEventStream.NOTE_OFF: NoteOff(ch, d1, d2);
			case MidiEventStream.PROGRAM: ProgramChange(ch, d1);
			case MidiEventStream.CONTROL: ControlChange(ch, d1, d2);
			case MidiEventStream.BEND: PitchBend(ch, MidiEventStream.bendOf(p));
			case MidiEventStream.TEMPO: Tempo(MidiEventStream.tempoOf(p));
			case MidiEventStream.TIME_SIG: TimeSignature(d1, d2);
			default: EndOfTrack;
		};
	}

	static function packFromMessage(msg:MidiMessage):Int
	{
		return switch (msg)
		{
			case NoteOn(c, n, v): (MidiEventStream.NOTE_ON << 28) | (c << 24) | (n << 16) | (v << 8);
			case NoteOff(c, n, v): (MidiEventStream.NOTE_OFF << 28) | (c << 24) | (n << 16) | (v << 8);
			case ProgramChange(c, p): (MidiEventStream.PROGRAM << 28) | (c << 24) | (p << 16);
			case ControlChange(c, ct, v): (MidiEventStream.CONTROL << 28) | (c << 24) | (ct << 16) | (v << 8);
			case PitchBend(c, v): (MidiEventStream.BEND << 28) | (c << 24) | (((v + 8192) & 0x7F) << 16) | (((v + 8192) >> 7) & 0x7F) << 8;
			case Tempo(t): (MidiEventStream.TEMPO << 28) | (((t >> 16) & 0xFF) << 16) | (((t >> 8) & 0xFF) << 8) | (t & 0xFF);
			case TimeSignature(n, d): (MidiEventStream.TIME_SIG << 28) | (n << 16) | (d << 8);
			case EndOfTrack: (MidiEventStream.END_OF_TRACK << 28);
		}
	}

	#if cpp
	static function detectCoreCount():Int
	{
		var count = -1;

		#if windows
		var env = Sys.getEnv("NUMBER_OF_PROCESSORS");
		if (env != null && env.length > 0)
			count = Std.parseInt(env);
		#else
		try
		{
			var info = sys.io.File.getContent("/proc/cpuinfo");
			count = 0;
			for (line in info.split("\n"))
				if (line.indexOf("processor") == 0)
					count++;
		}
		catch (e:Dynamic)
		{
			count = -1;
		}
		if (count <= 0)
		{
			var env = Sys.getEnv("NPROCESSORS_ONLN");
			if (env != null && env.length > 0)
				count = Std.parseInt(env);
		}
		#end

		if (count <= 0)
			return 4;
		// 强制跟随系统逻辑核心数。实测 7384 声部：1→4→8→16 路耗时
		// 34→12→9→5ms/chunk，32 路趋于饱和；封顶 64 仅防极端机器过度订阅。
		return Std.int(Math.max(1, Math.min(64, count)));
	}

	/** 惰性创建 worker；只有渲染压力真的超过阈值时才调用。 */
	function ensureWorkers():Void
	{
		if (workers != null || disposed)
			return;
		jobs = new Deque<MidiRenderJob>();
		doneSem = new Semaphore(0);
		exitSem = new Semaphore(0);
		workers = [];
		for (i in 0...workerCount)
			workers.push(Thread.create(workerLoop));
	}

	function workerLoop():Void
	{
		while (true)
		{
			var job = jobs.pop(true);
			if (job == null) // dispose() 发的哨兵
				break;
			renderVoicesInto(job);
			doneSem.release();
		}
		if (exitSem != null)
			exitSem.release();
	}

	/** 按声部分块渲染：该 worker 负责 voices 的一个子集，写自己的局部 buffer，避免共享写冲突。 */
	function renderVoicesInto(job:MidiRenderJob):Void
	{
		var list = job.voices;
		var out = job.out;
		var n = job.sampleCount;
		var start = job.start;
		var sr = job.sampleRate;
		var seed = job.noiseSeed;
		for (i in 0...n)
		{
			var sample = start + i;
			var sum = 0.0;
			for (v in list)
			{
				if (!v.active)
					continue;
				sum += MidiSynth.voiceSample(v, sample, sr, seed);
			}
			out[i] = sum;
		}
	}
	#end

	function renderRangeInto(from:Int, to:Int, buffer:Array<Float>, base:Int):Void
	{
		var list = voices;
		for (sample in from...to)
		{
			var sum = 0.0;
			for (v in list)
			{
				if (!v.active)
					continue;
				sum += MidiSynth.voiceSample(v, sample, sampleRate, noiseSeed);
			}
			buffer[sample - base] = sum;
		}
	}

	#if cpp
	public function dispose():Void
	{
		if (disposed)
			return;
		disposed = true;
		#if cpp
		if (sampler != null)
			sampler.disposeWorkers();
		#end
		if (workers == null)
			return;

		var n = workers.length;
		for (i in 0...n)
			jobs.add(null);
		// 等待每条 worker 真正退出，避免线程在 player 销毁后继续访问已释放的对象
		if (exitSem != null)
			for (i in 0...n)
				exitSem.acquire();
		workers = null;
		exitSem = null;
		doneSem = null;
		jobs = null;
	}

	inline function get_activeWorkers():Int
	{
		return workers == null ? 0 : workers.length;
	}
	#end

	inline function get_activeVoices():Int
	{
		return sampler != null ? sampler.activeVoices : voices.length;
	}

	/** 采样器模式下的事件分发：通道状态由 Sf2Synth 自己维护 */
	function applySamplerMessage(msg:MidiMessage, sample:Int):Void
	{
		switch (msg)
		{
			case NoteOn(channel, note, velocity):
				if (velocity > 0)
					sampler.noteOn(channel, note, velocity, sample);
				else
					sampler.noteOff(channel, note, sample);
			case NoteOff(channel, note, _):
				sampler.noteOff(channel, note, sample);
			case ProgramChange(channel, program):
				sampler.programChange(channel, program);
			case ControlChange(channel, controller, value):
				sampler.controlChange(channel, controller, value, sample);
			case PitchBend(channel, value):
				sampler.pitchBend(channel, value);
			case Tempo(_) | TimeSignature(_, _) | EndOfTrack:
				// 时间信息已在预处理阶段处理
		}
	}

	function get_totalNotes():Int { return totalNoteCount; }
	function get_playedNotes():Int { return playedNoteCount; }
	function get_peakVoices():Int { return peakVoiceCount; }
	function get_releasedVoices():Int { return releasedVoiceCount + (sampler != null ? sampler.droppedVoices + sampler.endedVoices : 0); }
	function get_lastRenderMs():Float { return lastRenderTimeMs; }
	function get_avgRenderMs():Float { return avgRenderTimeMs; }
	function get_renderCalls():Int { return renderCallCount; }
	function get_parallelHits():Int { return parallelHitCount; }
	function get_format():Int { return songFormat; }
	function get_tracks():Int { return songTracks; }
	function get_division():Int { return songDivision; }
	function get_eventCount():Int { return songEventCount; }
	function get_totalBeats():Float { return totalBeatsValue; }

	inline function get_notesPerSecond():Float
	{
		return npsWindowCount; // O(1)，由 advanceNoteWindow 每块维护
	}

	/** 推进 NPS 窗口：丢弃滑出最近 1 秒的音符，增量维护计数，定期压缩数组 */
	function advanceNoteWindow():Void
	{
		var lo = position - sampleRate;
		while (noteHead < noteTimes.length && noteTimes[noteHead] < lo)
		{
			noteHead++;
			npsWindowCount--;
		}
		// head 堆积超过 2048 或已到末尾时压缩，均摊开销、内存有界
		if (noteHead > 2048 || (noteHead > 0 && noteHead == noteTimes.length))
		{
			noteTimes.splice(0, noteHead);
			noteHead = 0;
		}
		if (npsWindowCount < 0)
			npsWindowCount = 0;
	}

	/** 找到当前采样点所在的 tempo 区间（返回区间起点） */
	function currentTempoPoint():TempoPoint
	{
		var p = tempoPoints[0];
		for (tp in tempoPoints)
		{
			if (tp.sample <= position)
				p = tp;
			else
				break;
		}
		return p;
	}

	function get_bpm():Float
	{
		var p = currentTempoPoint();
		return p != null && p.micros > 0 ? 60000000.0 / p.micros : 120.0;
	}

	function get_beat():Float
	{
		var p = currentTempoPoint();
		if (p == null)
			return 0;
		var secs = (position - p.sample) / sampleRate;
		return p.beat + secs * (1000000.0 / p.micros);
	}

	/** 跳转到指定采样点（用于进度条拖动/时间调整）。 */
	public function seek(sample:Int):Void
	{
		if (sample < 0)
			sample = 0;
		if (durationSamples > 0 && sample > durationSamples)
			sample = durationSamples;

		position = sample;
		voices = [];
		activeByKey = new Map();
		playedNoteCount = 0;
		noteTimes = [];
		noteHead = 0;
		npsWindowCount = 0;

		for (i in 0...16)
		{
			programs[i] = 0;
			volumes[i] = 1.0;
			bends[i] = 1.0;
		}

		// 重建跳转点之前的非音符状态（program / volume / bend）；
		// 跨越跳转点的音符不恢复，下一条 NoteOn 才重新发声。
		if (sampler != null)
			sampler.reset();
		eventIndex = 0;
		// 用 < 而不是 <=：正好落在跳转点的事件要留给第一次 renderChunk 处理
		while (eventIndex < eventsLen && eventSamples[eventIndex] < sample)
		{
			var msg = decodeMessage(eventPacked[eventIndex]);
			switch (msg)
			{
				case ProgramChange(channel, program):
					programs[channel] = program;
					if (sampler != null)
						sampler.programChange(channel, program);
				case ControlChange(channel, controller, value):
					if (controller == 7 || controller == 11)
						volumes[channel] = value / 127.0;
					if (sampler != null)
						sampler.controlChange(channel, controller, value, sample);
				case PitchBend(channel, value):
					bends[channel] = Math.pow(2, (value / 8192.0) * 2.0 / 12.0);
					if (sampler != null)
						sampler.pitchBend(channel, value);
				case NoteOn(_, _, v):
					// 跨过跳转点的音符不恢复（与波形路径一致），下一条 NoteOn 才发声
					if (v > 0)
						playedNoteCount++;
				default:
			}
			eventIndex++;
		}

		for (i in 0...SCOPE_SIZE)
			scope[i] = 0.0;
		scopeCursor = 0;
		scopeLength = 0;
		noiseSeed = 0x1F123BB5;
		finished = sample >= durationSamples && eventIndex >= eventsLen;
	}

	/** i=0 最旧，i=scopeLength-1 最新 */
	public inline function getScope(i:Int):Float
	{
		if (scope == null || i < 0 || i >= scopeLength)
			return 0;
		var index = scopeCursor - scopeLength + i;
		while (index < 0)
			index += SCOPE_SIZE;
		return scope[index % SCOPE_SIZE];
	}

	/**
	 * 产出下一批 PCM（16bit 立体声 little-endian 交织，无 WAV 头）。
	 * @param sampleCount 想要产出的采样点数（每点包含左右两个声道）；
	 *        实际返回值长度 = sampleCount * 4
	 */
	public function renderChunk(sampleCount:Int):Bytes
	{
		if (finished || sampleCount <= 0)
			return Bytes.alloc(0);

		var out = Bytes.alloc(sampleCount * 4);
		var start = position;
		var end = start + sampleCount;
		var renderStart = haxe.Timer.stamp();

		// 先把本块所有事件按真实采样点应用；纯函数式 voiceSample 会正确处理未来 start/release
		while (eventIndex < eventsLen && eventSamples[eventIndex] < end)
		{
			var evSample = eventSamples[eventIndex];
			var msg = decodeMessage(eventPacked[eventIndex]);
			if (sampler != null)
				applySamplerMessage(msg, evSample);
			else
				MidiSynth.applyMessage(msg, evSample, voices, programs, volumes, bends, activeByKey);
			switch (msg)
			{
				case NoteOn(_, _, v):
					if (v > 0)
					{
						playedNoteCount++;
						npsWindowCount++;
						// 记录 NoteOn 采样位置用于 NPS 滑窗（不截断，由 advanceNoteWindow 淘汰过期项）
						noteTimes.push(evSample);
					}
				default:
			}
			eventIndex++;
		}
		var limit = get_effectiveVoiceLimit();
		if (sampler != null)
		{
			if (sampler.voiceLimit != limit)
				sampler.voiceLimit = limit;
		}
		else if (voices.length > limit)
			voices.splice(0, voices.length - limit);

		var mix = new Array<Float>();
		for (i in 0...sampleCount)
			mix.push(0.0);

		// 采样器按左右声道分开混音；波形合成没有声像，左右共用同一份（下面的写回循环会
		// 把同一个 mono 缓冲写到两个声道）
		var mixL = mix;
		var mixR = mix;

		if (sampler != null)
		{
			mixL = new Array<Float>();
			mixR = new Array<Float>();
			for (i in 0...sampleCount)
			{
				mixL.push(0.0);
				mixR.push(0.0);
			}
			// 采样声部有状态（滤波器/包络/相位），必须顺序渲染，且每个声部自己推进游标
			// 先把超出上限的旧声部裁掉：上限可能刚被自适应调低，不裁的话过载永远恢复不了
			sampler.trimVoices(limit, start);
			sampler.render(mixL, mixR, start, sampleCount);
		}
		#if cpp
		else if (!disposed && voices.length >= parallelMinVoices)
		{
			ensureWorkers();
			if (workers != null)
			{
				// 按声部分块（而非按采样分块）：每个 worker 拿一个 voice 子集，
				// 渲染全部 sampleCount 个采样到自己的局部 buffer。
				// 旧方案按采样分块时，32 线程每块仅 64 采样，同步开销吃掉并行收益。
				var n = workers.length;
				var vcount = voices.length;
				var perVoice = Std.int(Math.ceil(vcount / n));
				var partials:Array<Array<Float>> = [];
				var expected = 0;
				var vfrom = 0;
				while (vfrom < vcount && expected < n)
				{
					var vto = Std.int(Math.min(vcount, vfrom + perVoice));
					var subset = voices.slice(vfrom, vto);
					var partial = new Array<Float>();
					for (i in 0...sampleCount)
						partial.push(0.0);
					partials.push(partial);
					jobs.add(new MidiRenderJob(start, sampleCount, sampleRate, noiseSeed, subset, partial));
					vfrom = vto;
					expected++;
				}
				// Semaphore 阻塞等待所有 worker 完成
				for (i in 0...expected)
					doneSem.acquire();
				// 合并各 worker 的局部 buffer 到 mix
				for (p in partials)
					for (i in 0...sampleCount)
						mix[i] += p[i];
				parallelHitCount++;
			}
			else
				renderRangeInto(start, end, mix, start);
		}
		else
			renderRangeInto(start, end, mix, start);
		#else
		if (sampler == null)
			renderRangeInto(start, end, mix, start);
		#end

		// 尾音结束的声部统一回收，每个 chunk 只压缩一次数组
		for (v in voices)
			if (v.releaseStart >= 0 && end - v.releaseStart >= MidiSynth.RELEASE_SAMPLES)
				v.active = false;
		var write = 0;
		for (v in voices)
		{
			if (!v.active)
			{
				// 同步清理活跃索引：仅当 map 仍指向这个 voice 时才删，
				// 避免同音后来又 NoteOn 时误删新 voice
				var key = MidiSynth.voiceKey(v.channel, v.note);
				if (activeByKey.get(key) == v)
					activeByKey.remove(key);
				releasedVoiceCount++;
				continue;
			}
			voices[write] = v;
			write++;
		}
		if (write < voices.length)
			voices.splice(write, voices.length - write);
		var liveVoices = get_activeVoices();
		if (liveVoices > peakVoiceCount)
			peakVoiceCount = liveVoices;

		var gain = autoGain ? (0.32 / (1 + liveVoices * 0.02)) : fixedGain;
		for (i in 0...sampleCount)
		{
			var l = mixL[i] * gain;
			var r = mixR[i] * gain;
			if (l > 1.0)
				l = 1.0;
			else if (l < -1.0)
				l = -1.0;
			if (r > 1.0)
				r = 1.0;
			else if (r < -1.0)
				r = -1.0;

			scope[scopeCursor] = (l + r) * 0.5;
			scopeCursor = (scopeCursor + 1) % SCOPE_SIZE;
			if (scopeLength < SCOPE_SIZE)
				scopeLength++;

			analysisBuf[analysisCursor] = (l + r) * 0.5;
			analysisCursor = (analysisCursor + 1) % ANALYSIS_SIZE;
			if (analysisFilled < ANALYSIS_SIZE)
				analysisFilled++;

			var pl = Std.int(l * 32767);
			if (pl < 0)
				pl += 65536;
			var pr = Std.int(r * 32767);
			if (pr < 0)
				pr += 65536;
			var offset = i * 4;
			out.set(offset, pl & 0xFF);
			out.set(offset + 1, (pl >> 8) & 0xFF);
			out.set(offset + 2, pr & 0xFF);
			out.set(offset + 3, (pr >> 8) & 0xFF);
		}

		var cost = haxe.Timer.stamp() - renderStart;
		lastRenderTimeMs = cost * 1000;
		renderCallCount++;
		if (renderCallCount == 1)
			avgRenderTimeMs = lastRenderTimeMs;
		else
			avgRenderTimeMs = avgRenderTimeMs * 0.9 + lastRenderTimeMs * 0.1;

		if (adaptiveVoices)
		{
			var budget = sampleCount / sampleRate;
			var ceiling = sampler != null ? samplerVoiceCeiling : MidiSynth.MAX_VOICES;
			// 用滑动平均而不是单块耗时来判断：线程数扩容、GC、系统调度这类一次性尖峰
			// 只是偶发超时，按单块立刻砍声部会听到“突然少音”，声部降下去后限值又涨回来，
			// 形成“一扩容就掉音 → 声部变少 → 再涨回去”的来回震荡。
			var costSec = avgRenderTimeMs / 1000;
			if (costSec > budget * 0.8)
			{
				// 超预算时按超标倍数一次收敛到 70% 预算，避免“每块只降 25%”要十几块才追上
				var factor = budget / costSec * 0.7;
				if (factor > 0.9)
					factor = 0.9;
				if (factor < 0.5)
					factor = 0.5;
				voiceLimit = Std.int(Math.max(64, voiceLimit * factor));
			}
			else if (costSec < budget * 0.4)
				voiceLimit = Std.int(Math.min(ceiling, voiceLimit * 1.25 + 16));
		}

		position = end;
		advanceNoteWindow();
		if (eventIndex >= eventsLen && get_activeVoices() == 0 && position >= durationSamples)
			finished = true;

		return out;
	}
}

/** tempo map 的一个变化点 */
private typedef TempoPoint =
{
	var sample:Int;
	var beat:Float;
	var micros:Int;
}

class MidiRenderJob
{
	public var start:Int;
	public var sampleCount:Int;
	public var sampleRate:Int;
	public var noiseSeed:Int;
	public var voices:Array<MidiVoice>;
	public var out:Array<Float>;

	public function new(start:Int, sampleCount:Int, sampleRate:Int, noiseSeed:Int, voices:Array<MidiVoice>, out:Array<Float>)
	{
		this.start = start;
		this.sampleCount = sampleCount;
		this.sampleRate = sampleRate;
		this.noiseSeed = noiseSeed;
		this.voices = voices;
		this.out = out;
	}
}

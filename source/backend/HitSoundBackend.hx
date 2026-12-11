package backend;

import flixel.FlxG;
import openfl.media.Sound;

#if lime_openal
import lime.media.openal.AL;
import lime.media.openal.ALBuffer;
import lime.media.openal.ALC;
import lime.media.openal.ALContext;
import lime.media.openal.ALSource;

/**
 * 直接 OpenAL 的一次性短音效后端。
 *
 * 与之前基于 FlxSound 的池不同：命中时不再 new FlxSound / SoundChannel，
 * 也不往 FlxG.sound.list 里塞对象，只做AL.sourcePlay()，主线程分配降到最低。
 * 解码后的 PCM 按 Sound 实例缓存成 ALBuffer，只上传一次。
 *
 * 非 OpenAL 平台（HTML5/iOS 等）自动回退到 FlxG.sound.play()，
 * 不改变模组脚本可见的 playSound/FlxG.sound API。
 */
class HitSoundBackend
{
	// 池大小上限：4096 远超任何音频驱动实际可提供的并发 source 数。
	// 请求超过驱动能力时会在 new() 里逐级减半重试，落到驱动实际支持的上限。
	static inline var MAX_SOURCE_COUNT:Int = 4096;
	// 递减重试的下限：低于此值仍失败就放弃池化、走 FlxG 回退
	static inline var MIN_RETRY_COUNT:Int = 8;

	var sources:Array<ALSource> = [];
	var buffers:Map<Sound, ALBuffer> = new Map();
	var failed:Map<Sound, Bool> = new Map();
	var cursor:Int = 0;
	var ctx:ALContext = null;
	#if HITSOUND_DEBUG
	var debugPlayCount:Int = 0;
	var debugTotalMs:Float = 0;
	var debugMaxMs:Float = 0;
	#end

	public function new()
	{
		// 池化开关与大小从设置读取；0/关闭时不建 source，play() 自动走 FlxG 回退
		var count:Int = ClientPrefs.data.hitsoundPooling ? ClientPrefs.data.hitsoundPoolSize : 0;
		if (count < 0) count = 0;
		if (count > MAX_SOURCE_COUNT) count = MAX_SOURCE_COUNT;
		#if HITSOUND_DEBUG
		trace('[HitSoundBackend] pool setting: pooling=${ClientPrefs.data.hitsoundPooling} size=${ClientPrefs.data.hitsoundPoolSize} effective=$count');
		#end
		if (count == 0) return;

		try
		{
			ctx = ALC.getCurrentContext();
			if (ctx == null)
			{
				#if HITSOUND_DEBUG trace('[HitSoundBackend] no OpenAL context -> fallback'); #end
				return;
			}
			ALC.makeContextCurrent(ctx);
			// 逐级递减重试：设置值超过驱动可提供的 source 上限时，genSources 会返回 null
			// 或抛错。减半重试直到成功，落到驱动实际能给的并发数；全失败才走 FlxG 回退。
			var target:Int = count;
			while (target >= MIN_RETRY_COUNT)
			{
				try
				{
					var generated:Array<ALSource> = AL.genSources(target);
					if (generated != null && generated.length > 0)
					{
						sources = generated;
						break;
					}
					#if HITSOUND_DEBUG
					trace('[HitSoundBackend] genSources($target) returned none, halving');
					#end
				}
				catch (e:Dynamic)
				{
					#if HITSOUND_DEBUG
					trace('[HitSoundBackend] genSources($target) failed: $e, halving');
					#end
				}
				target = Std.int(target / 2);
			}
			#if HITSOUND_DEBUG
			trace('[HitSoundBackend] OpenAL path active, sources=${sources.length} (requested=$count)');
			#end
		}
		catch (e:Dynamic)
		{
			// 极端情况下 genSources 已成功但后续抛错：已创建的 source 也要释放
			if (sources.length > 0)
			{
				try { AL.deleteSources(sources); } catch (_:Dynamic) {}
			}
			sources = [];
			#if HITSOUND_DEBUG trace('[HitSoundBackend] OpenAL init failed -> fallback: $e'); #end
		}
	}

	public function play(sound:Sound, volume:Float = 1.0, ?pitch:Float, ?pan:Float):Void
	{
		#if HITSOUND_DEBUG
		var t0:Float = haxe.Timer.stamp();
		#end
		playInternal(sound, volume, pitch, pan);
		#if HITSOUND_DEBUG
		var ms:Float = (haxe.Timer.stamp() - t0) * 1000;
		debugTotalMs += ms;
		if (ms > debugMaxMs) debugMaxMs = ms;
		if (debugPlayCount > 0 && debugPlayCount % 100 == 0)
			trace('[HitSoundBackend] timing over $debugPlayCount calls: avg=${debugTotalMs / debugPlayCount}ms max=${debugMaxMs}ms');
		#end
	}

	function playInternal(sound:Sound, volume:Float = 1.0, ?pitch:Float, ?pan:Float):Void
	{
		if (sound == null) return;

		if (sources.length == 0)
		{
			fallback(sound, volume, pitch, pan, 'no AL sources');
			return;
		}

		var buffer:ALBuffer = getBuffer(sound);
		if (buffer == null)
		{
			fallback(sound, volume, pitch, pan, 'no PCM/buffer');
			return;
		}

		var src:ALSource = null;
		var start:Int = cursor;
		try
		{
			for (i in 0...sources.length)
			{
				var s:ALSource = sources[cursor];
				cursor = (cursor + 1) % sources.length;
				if (Std.int(AL.getSourcei(s, AL.SOURCE_STATE)) != AL.PLAYING)
				{
					src = s;
					break;
				}
			}
			// 全部在响：抢占指针当前的 source（最旧），保证新命中听得到
			if (src == null) src = sources[start];
		}
		catch (e:Dynamic)
		{
			// OpenAL 状态查询失败（context 丢失等）：立刻回退原版路径
			fallback(sound, volume, pitch, pan, 'AL state query failed: $e');
			return;
		}

		try
		{
			AL.sourceStop(src);
			AL.sourcei(src, AL.BUFFER, buffer);

			var gain:Float = volume * FlxG.sound.volume;
			if (FlxG.sound.muted) gain = 0;
			if (gain < 0) gain = 0;
			else if (gain > 1) gain = 1;
			AL.sourcef(src, AL.GAIN, gain);
			AL.sourcef(src, AL.PITCH, pitch != null ? pitch : 1.0);
			// OpenAL 声像：x=-1 左、+1 右；每次播放都重设，避免复用 source 时残留上一次的 pan
			AL.source3f(src, AL.POSITION, pan != null ? pan : 0, 0, -1);

			AL.sourcePlay(src);
			#if HITSOUND_DEBUG
			debugPlayCount++;
			if (debugPlayCount <= 3 || debugPlayCount % 100 == 0)
				trace('[HitSoundBackend] AL sourcePlay #$debugPlayCount volume=$volume pitch=$pitch');
			#end
		}
		catch (e:Dynamic)
		{
			fallback(sound, volume, pitch, pan, 'AL play failed: $e');
		}
	}

	function getBuffer(sound:Sound):ALBuffer
	{
		if (buffers.exists(sound)) return buffers.get(sound);
		if (failed.exists(sound)) return null;

		var audio = null;
		try { audio = @:privateAccess sound.__buffer; }
		catch (e:Dynamic) { failed.set(sound, true); return null; }
		if (audio == null || audio.data == null || audio.data.length == 0)
		{
			failed.set(sound, true);
			return null;
		}

		var format:Int = -1;
		if (audio.bitsPerSample == 8)
		{
			if (audio.channels == 1) format = AL.FORMAT_MONO8;
			else if (audio.channels == 2) format = AL.FORMAT_STEREO8;
		}
		else
		{
			if (audio.channels == 1) format = AL.FORMAT_MONO16;
			else if (audio.channels == 2) format = AL.FORMAT_STEREO16;
		}
		if (format < 0 || audio.sampleRate <= 0)
		{
			failed.set(sound, true);
			return null;
		}

		var buf:ALBuffer = null;
		try
		{
			var generated:Array<ALBuffer> = AL.genBuffers(1);
			if (generated == null || generated.length == 0 || generated[0] == null)
			{
				failed.set(sound, true);
				return null;
			}
			buf = generated[0];
			AL.bufferData(buf, format, audio.data, audio.data.length, audio.sampleRate);
			buffers.set(sound, buf);
			return buf;
		}
		catch (e:Dynamic)
		{
			// bufferData 失败时 genBuffers 已经创建了一个空 buffer，必须删掉
			if (buf != null)
			{
				try { AL.deleteBuffers([buf]); } catch (_:Dynamic) {}
			}
			failed.set(sound, true);
			return null;
		}
	}

	function fallback(sound:Sound, volume:Float, ?pitch:Float, ?pan:Float, ?reason:String):Void
	{
		#if HITSOUND_DEBUG
		trace('[HitSoundBackend] FlxG fallback (${reason != null ? reason : "non-OpenAL platform"})');
		#end
		var snd = FlxG.sound.play(sound, volume);
		if (snd != null && pan != null) snd.pan = pan;
		#if FLX_PITCH
		if (snd != null && pitch != null) snd.pitch = pitch;
		#end
	}

	public function destroy():Void
	{
		// 逐项 try：某个 source/buffer 出错不能跳过其余对象的释放
		for (s in sources)
		{
			try { AL.sourceStop(s); } catch (e:Dynamic) {}
		}
		if (sources.length > 0)
		{
			try { AL.deleteSources(sources); } catch (e:Dynamic) {}
		}
		for (b in buffers)
		{
			try { AL.deleteBuffers([b]); } catch (e:Dynamic) {}
		}
		sources = [];
		buffers.clear();
		failed.clear();
	}
}
#else

/**
 * 非 OpenAL 平台：保持原版行为，全部走 FlxG.sound.play()。
 */
class HitSoundBackend
{
	public function new()
	{
		#if HITSOUND_DEBUG trace('[HitSoundBackend] compiled without lime_openal -> FlxG only'); #end
	}

	public function play(sound:Sound, volume:Float = 1.0, ?pitch:Float, ?pan:Float):Void
	{
		if (sound == null) return;
		#if HITSOUND_DEBUG trace('[HitSoundBackend] FlxG.sound.play (non-OpenAL build)'); #end
		var snd = FlxG.sound.play(sound, volume);
		if (snd != null && pan != null) snd.pan = pan;
		#if FLX_PITCH
		if (snd != null && pitch != null) snd.pitch = pitch;
		#end
	}

	public function destroy():Void {}
}
#end

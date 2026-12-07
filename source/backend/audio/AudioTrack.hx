package backend.audio;

import haxe.io.Bytes;
import lime.media.AudioBuffer;
import openfl.media.Sound;
import openfl.media.SoundChannel;
import openfl.media.SoundTransform;

#if cpp
import hxdr_libs.Flac;
import hxdr_libs.Mp3;
import hxdr_libs.Wav;
#end

/**
 *  独立音频轨 —— 仅供「音频播放器」界面使用。
 *
 *  刻意不经过 Paths.currentTrackedSounds / FlxG.sound.music：
 *  播放器的文件来自外部（SAF / 文件对话框），格式也不受 SOUND_EXT 限制，
 *  塞进 gameplay 缓存会污染三方模组的资源查找。
 *
 *  解码策略：
 *    MP3 / FLAC / WAV -> hxdr_libs（dr_libs，整段解码成 16bit PCM）
 *    OGG              -> Lime 原生 AudioBuffer.fromBytes（lime_vorbis）
 *  非 cpp 平台 hxdr_libs 不可用，统一退回 Lime 原生解码（能解什么看平台）。
 */
class AudioTrack
{
	/** 最近一次 load() 的失败原因，供 UI 显示 */
	public static var lastError:String = '';

	public final name:String;
	public final format:String;
	public final sound:Sound;
	/** 毫秒 */
	public final duration:Float;

	var channel:SoundChannel = null;
	var pausedAt:Float = 0;
	var playingFlag:Bool = false;
	var vol:Float = 1;
	var loopFlag:Bool = false;

	public var playing(get, never):Bool;
	inline function get_playing():Bool
		return playingFlag;

	public var position(get, set):Float;
	function get_position():Float
	{
		if (playingFlag && channel != null)
			return channel.position;
		return pausedAt;
	}

	function set_position(ms:Float):Float
	{
		var p:Float = ms < 0 ? 0 : (ms > duration ? duration : ms);
		pausedAt = p;
		if (playingFlag)
			startAt(p);
		return p;
	}

	public var volume(get, set):Float;
	function get_volume():Float
		return vol;

	function set_volume(v:Float):Float
	{
		vol = v < 0 ? 0 : (v > 1 ? 1 : v);
		if (channel != null)
			channel.soundTransform = new SoundTransform(vol);
		return vol;
	}

	public var loop(get, set):Bool;
	function get_loop():Bool
		return loopFlag;

	function set_loop(v:Bool):Bool
	{
		var wasPlaying:Bool = playingFlag;
		var at:Float = pausedAt;
		if (wasPlaying)
			stop();
		loopFlag = v;
		if (wasPlaying)
		{
			pausedAt = at;
			play();
		}
		return loopFlag;
	}

	/** 左右声道峰值 0..1，供播放器画电平表；未播放时为 0 */
	public var peakLeft(get, never):Float;
	inline function get_peakLeft():Float
		return (playingFlag && channel != null) ? channel.leftPeak : 0;

	public var peakRight(get, never):Float;
	inline function get_peakRight():Float
		return (playingFlag && channel != null) ? channel.rightPeak : 0;

	function new(name:String, format:String, sound:Sound, duration:Float)
	{
		this.name = name;
		this.format = format;
		this.sound = sound;
		this.duration = duration;
	}

	/**
	 *  从文件字节创建音轨。失败返回 null，原因写在 AudioTrack.lastError。
	 */
	public static function load(bytes:Bytes, displayName:String):Null<AudioTrack>
	{
		lastError = '';
		if (bytes == null || bytes.length < 4)
		{
			lastError = 'File is empty';
			return null;
		}

		var fmt:String = sniff(bytes, displayName);
		if (fmt == 'unknown')
		{
			lastError = 'Unsupported format (use MP3 / OGG / WAV / FLAC)';
			return null;
		}

		var buffer:AudioBuffer = null;
		try
		{
			buffer = switch (fmt)
			{
				case 'mp3':
					#if cpp Mp3.fromBytes(bytes); #else AudioBuffer.fromBytes(bytes); #end
				case 'flac':
					#if cpp Flac.fromBytes(bytes); #else AudioBuffer.fromBytes(bytes); #end
				case 'wav':
					#if cpp Wav.fromBytes(bytes); #else AudioBuffer.fromBytes(bytes); #end
				case 'ogg':
					AudioBuffer.fromBytes(bytes);
				default:
					null;
			};
		}
		catch (e:Dynamic)
		{
			lastError = 'Decode failed: $e';
			return null;
		}

		if (buffer == null)
		{
			lastError = 'Decode failed (unsupported or corrupt $fmt)';
			return null;
		}
		if (buffer.channels <= 0 || buffer.sampleRate <= 0)
		{
			lastError = 'Invalid audio header';
			return null;
		}

		// HTML5/Howler 走 src，data 为空是合法的；原生目标必须有 PCM
		#if !html5
		if (buffer.data == null || buffer.data.length == 0)
		{
			lastError = 'Decode returned no samples';
			return null;
		}
		#end

		var s:Sound = null;
		try
		{
			s = Sound.fromAudioBuffer(buffer);
		}
		catch (e:Dynamic)
		{
			lastError = 'Sound create failed: $e';
			return null;
		}
		if (s == null)
		{
			lastError = 'Sound create failed';
			return null;
		}

		var len:Float = s.length;
		if (len <= 0)
		{
			lastError = 'Duration is zero';
			return null;
		}

		return new AudioTrack(displayName, fmt, s, len);
	}

	/**
	 *  从本地文件路径创建音轨（Android 播放器专用）。
	 *  与 load(bytes) 的区别：解码器直接读文件（hxdr_libs.fromFile / Lime 原生），
	 *  不再把整首歌塞进 Base64 或 Haxe Bytes，因此不受 16MB 上限约束，峰值内存也更低。
	 *  解码完成后临时文件由本方法删除；失败返回 null 并删除临时文件。
	 */
	public static function loadFromFile(path:String, displayName:String):Null<AudioTrack>
	{
		lastError = '';
		if (path == null || path.length == 0)
		{
			lastError = 'No file path';
			return null;
		}

		// 先读文件头做格式嗅探；只读前 12 字节，绝不把整首歌读进内存。
		var fmt:String = 'unknown';
		try
		{
			#if sys
			var fin:sys.io.FileInput = sys.io.File.read(path, false);
			var head:haxe.io.Bytes = fin.read(12);
			fin.close();
			if (head == null || head.length < 4)
			{
				lastError = 'File is too small';
				deleteTemp(path);
				return null;
			}
			fmt = sniff(head, displayName);
			#else
			fmt = sniff(null, displayName);
			#end
		}
		catch (e:Dynamic)
		{
			lastError = 'Cannot read file: $e';
			deleteTemp(path);
			return null;
		}
		if (fmt == 'unknown')
		{
			lastError = 'Unsupported format (use MP3 / OGG / WAV / FLAC)';
			deleteTemp(path);
			return null;
		}

		var buffer:AudioBuffer = null;
		try
		{
			buffer = switch (fmt)
			{
				case 'mp3':
					#if cpp Mp3.fromFile(path); #else AudioBuffer.fromFile(path); #end
				case 'flac':
					#if cpp Flac.fromFile(path); #else AudioBuffer.fromFile(path); #end
				case 'wav':
					#if cpp Wav.fromFile(path); #else AudioBuffer.fromFile(path); #end
				case 'ogg':
					AudioBuffer.fromFile(path);
				default:
					null;
			};
		}
		catch (e:Dynamic)
		{
			lastError = 'Decode failed: $e';
		}

		// 解码完成后不再需要磁盘上的临时文件，无论成败都删掉。
		deleteTemp(path);

		if (buffer == null)
		{
			if (lastError == '') lastError = 'Decode failed (unsupported or corrupt $fmt)';
			return null;
		}
		if (buffer.channels <= 0 || buffer.sampleRate <= 0)
		{
			lastError = 'Invalid audio header';
			return null;
		}
		#if !html5
		if (buffer.data == null || buffer.data.length == 0)
		{
			lastError = 'Decode returned no samples';
			return null;
		}
		#end

		var s:Sound = null;
		try
		{
			s = Sound.fromAudioBuffer(buffer);
		}
		catch (e:Dynamic)
		{
			lastError = 'Sound create failed: $e';
			return null;
		}
		if (s == null)
		{
			lastError = 'Sound create failed';
			return null;
		}

		var len:Float = s.length;
		if (len <= 0)
		{
			lastError = 'Duration is zero';
			return null;
		}
		return new AudioTrack(displayName, fmt, s, len);
	}

	static function deleteTemp(path:String):Void
	{
		#if sys
		try
		{
			if (sys.FileSystem.exists(path))
				sys.FileSystem.deleteFile(path);
		}
		catch (e:Dynamic) {}
		#end
	}

	/**
	 *  按文件头判断格式；头不匹配时退回扩展名。
	 *  三方模组的文件名经常大小写混用，所以全部转小写比较。
	 */
	public static function sniff(?bytes:Bytes, ?name:String):String
	{
		if (bytes != null && bytes.length >= 4)
		{
			var b0:Int = bytes.get(0);
			var b1:Int = bytes.get(1);
			var b2:Int = bytes.get(2);
			var b3:Int = bytes.get(3);

			// OggS
			if (b0 == 0x4F && b1 == 0x67 && b2 == 0x67 && b3 == 0x53)
				return 'ogg';
			// fLaC
			if (b0 == 0x66 && b1 == 0x4C && b2 == 0x61 && b3 == 0x43)
				return 'flac';
			// RIFF....WAVE
			if (b0 == 0x52 && b1 == 0x49 && b2 == 0x46 && b3 == 0x46 && bytes.length >= 12)
			{
				if (bytes.get(8) == 0x57 && bytes.get(9) == 0x41 && bytes.get(10) == 0x56 && bytes.get(11) == 0x45)
					return 'wav';
			}
			// ID3 或 MPEG 帧同步 (11111111 xxx)
			if ((b0 == 0x49 && b1 == 0x44 && b2 == 0x33) || (b0 == 0xFF && (b1 & 0xE0) == 0xE0))
				return 'mp3';
		}

		if (name != null)
		{
			var ext:String = name.toLowerCase();
			var dot:Int = ext.lastIndexOf('.');
			if (dot >= 0)
			{
				ext = ext.substr(dot + 1);
				switch (ext)
				{
					case 'mp3': return 'mp3';
					case 'ogg', 'oga': return 'ogg';
					case 'wav': return 'wav';
					case 'flac': return 'flac';
				}
			}
		}
		return 'unknown';
	}

	public function play():Void
	{
		startAt(pausedAt >= duration ? 0 : pausedAt);
	}

	function startAt(ms:Float):Void
	{
		if (channel != null)
		{
			channel.removeEventListener(openfl.events.Event.SOUND_COMPLETE, onSoundComplete);
			channel.stop();
			channel = null;
		}
		try
		{
			// 不要传 startTime 给 Sound.play()：OpenFL 内部会 Std.int() 把秒截断成整数，
			// seek 会退化为整秒。改为从 0 播放，再用 channel.position 精确定位（毫秒）。
			channel = sound.play(0, 0, new SoundTransform(vol));
			if (channel != null)
			{
				channel.addEventListener(openfl.events.Event.SOUND_COMPLETE, onSoundComplete);
				if (ms > 0)
					channel.position = ms;
			}
		}
		catch (e:Dynamic)
		{
			channel = null;
		}
		playingFlag = channel != null;
		if (!playingFlag)
			pausedAt = ms;
	}

	function onSoundComplete(_:Dynamic):Void
	{
		if (!loopFlag)
		{
			playingFlag = false;
			pausedAt = duration;
			return;
		}
		// 循环：事件回调里重新起一条 channel（旧的已自然结束）
		pausedAt = 0;
		startAt(0);
	}

	public function pause():Void
	{
		if (!playingFlag)
			return;
		var p:Float = position;
		if (channel != null)
		{
			channel.removeEventListener(openfl.events.Event.SOUND_COMPLETE, onSoundComplete);
			channel.stop();
			channel = null;
		}
		playingFlag = false;
		pausedAt = p;
	}

	public function stop():Void
	{
		// 注意：不要清 loopFlag —— 循环设置由 UI 的 LOOP 按钮管理，
		// 停止只是回到开头，再按 PLAY 仍应保持之前的循环状态
		if (channel != null)
		{
			channel.removeEventListener(openfl.events.Event.SOUND_COMPLETE, onSoundComplete);
			channel.stop();
			channel = null;
		}
		playingFlag = false;
		pausedAt = 0;
	}

	public function destroy():Void
	{
		stop();
		// Sound 由本类独占，不进任何全局缓存，可以直接关掉底层缓冲
		try
		{
			sound.close();
		}
		catch (e:Dynamic) {}
	}
}

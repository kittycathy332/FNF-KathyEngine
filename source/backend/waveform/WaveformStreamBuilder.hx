package backend.waveform;

import haxe.Int64;
import haxe.io.Bytes;
import flixel.addons.display.waveform.FlxWaveformBuffer;
import lime.media.AudioBuffer;
import lime.utils.Float32Array;
using flixel.addons.display.waveform._internal.BytesExt;
#if lime_vorbis
import lime.media.vorbis.VorbisFile;
import lime.media.vorbis.VorbisInfo;
#end

/**
 * [项目补丁] 分帧增量解码波形包络。
 *
 * 用途：把「整首 ogg 完整解码成 54MB PCM」换成「边读边降采样成 ~0.5MB 包络」，
 * 并且把解码工作摊到多帧（每帧只读一小块），主线程不会一次性卡 2.4 秒。
 *
 * 用法：
 *   var b = WaveformStreamBuilder.begin(vorbis, 128);
 *   while (!b.done) { var progressed = b.step(256 * 1024); } // 每帧调用一次 step
 *   var buf = b.finish();
 *   flxWaveform.loadDataFromFlxWaveformBuffer(buf);
 *
 * 注意：VorbisFile 句柄由调用方持有/释放；builder 不 close 它。
 */
class WaveformStreamBuilder
{
	#if lime_vorbis
	public var vorbis:VorbisFile;
	#end

	/** 降采样后的等效采样率（原 rate / downsample） */
	public var envelopeRate:Float = 0;
	/** 是否立体声 */
	public var stereo:Bool = false;
	/** 是否读完 */
	public var done:Bool = false;
	/** 解码进度 0~1（供 UI 显示） */
	public var progress(get, never):Float;
	inline function get_progress():Float
		return (totalSamples > 0) ? (readSamples / totalSamples) : (done ? 1 : 0);
	/** 总包络格数 */
	public var envelopeLen:Int = 0;

	var downsample:Int;
	var totalSamples:Int;      // 原始采样帧数（每声道）
	var readSamples:Int = 0;   // 已读采样帧数（每声道）
	var left:Float32Array;
	var right:Float32Array;
	var readBuf:Bytes;
	var channels:Int;

	function new() {}

	#if lime_vorbis
	public static function begin(vorbis:VorbisFile, downsample:Int):WaveformStreamBuilder
	{
		var b = new WaveformStreamBuilder();
		b.vorbis = vorbis;
		b.downsample = downsample < 1 ? 1 : downsample;
		var info:VorbisInfo = vorbis.info();
		if (info == null) { b.done = true; return b; }

		b.channels = info.channels == 2 ? 2 : 1;
		b.stereo = b.channels == 2;
		var rate:Float = info.rate > 0 ? info.rate : 44100;
		b.envelopeRate = rate / b.downsample;

		var total:Int64 = vorbis.pcmTotal();
		b.totalSamples = Std.int(Int64.toInt(total)); // 318s*44100 ≈ 1400万 < 2^31，安全
		b.envelopeLen = Math.ceil(b.totalSamples / b.downsample);
		if (b.envelopeLen < 1) b.envelopeLen = 1;

		b.left = new Float32Array(b.envelopeLen);
		b.right = b.stereo ? new Float32Array(b.envelopeLen) : null;
		// 一次读 256KB，step 里按 budget 限制实际读取量；16-bit 2 声道 = 4 字节/帧
		b.readBuf = Bytes.alloc(256 * 1024);
		return b;
	}

	/**
	 * 读一小块并更新包络。maxBytes 是本次最多读取的字节数（控制单帧耗时）。
	 * 对齐 flixel-waveform 库 fromVorbisFile 的做法：每次 read 固定 4096 字节。
	 * @return 本次是否读到了数据
	 */
	public function step(maxBytes:Int):Bool
	{
		if (done) return false;
		var frameBytes:Int = 2 * channels; // 16-bit
		var budget:Int = maxBytes;
		if (budget > 64 * 1024) budget = 64 * 1024; // 单帧最多 64KB，避免过度解码

		var any:Bool = false;
		while (budget > 0)
		{
			// 与库一致：每次 4096 字节写入临时缓冲起点
			var want:Int = 4096;
			if (want > budget) want = budget;
			want = Std.int(want / frameBytes) * frameBytes;
			if (want < frameBytes) break;

			var got:Int = vorbis.read(readBuf, 0, want, false, 2, true);
			if (got <= 0) { done = true; break; }
			any = true;

			var frames:Int = Std.int(got / frameBytes);
			for (f in 0...frames)
			{
				var bytePos:Int = f * frameBytes;
				var l:Float = readBuf.normalizeInt16(bytePos);
				var r:Float = stereo ? readBuf.normalizeInt16(bytePos + 2) : l;

				var envIdx:Int = Std.int(readSamples / downsample);
				if (envIdx >= envelopeLen) { done = true; break; }

				// 关键：每个桶只存「一个真实采样」(抽样)，不取峰值！
				// 取峰值会让 RMS/峰值≈1.0 → 响度层(RMS)与波形层(峰值)重合，看不出差别。
				// 实测：完整PCM的RMS/峰值≈0.65；抽样≈0.68(保真)；取峰值=1.0(失真)。
				// 每个 downsample 桶里只保留第一个采样，其余丢弃：
				if (readSamples % downsample == 0)
				{
					left[envIdx] = l;
					if (right != null) right[envIdx] = r;
				}

				readSamples++;
			}
			budget -= got;
			if (done) break;
		}

		if (readSamples >= totalSamples) done = true;
		return any;
	}

	/** 生成可用于 FlxWaveform 的 buffer（包络已按 downsample 缩放采样率） */
	public function finish():FlxWaveformBuffer
	{
		// 用 @:privateAccess 调用库里的私有构造与 ChannelPair，避免覆盖整个库类。
		// 这样补丁只是一个新增文件，不动 haxelib、也不覆盖任何现有类。
		var channels:Int = (right != null) ? 2 : 1;
		@:privateAccess
		var pair = new flixel.addons.display.waveform.FlxWaveformBuffer.ChannelPair(left, right);
		@:privateAccess
		var fb = new FlxWaveformBuffer(envelopeRate, 16, channels, pair);
		// 同一份包络 buffer 会被前台/后台多个 FlxWaveform 共享并缓存在 _waveFbBuffers 里，
		// 默认 autoDestroy=true 会在某个精灵重新 loadData 时把它直接 destroy 掉 → 整条频谱空白。
		fb.autoDestroy = false;
		return fb;
	}

	#else
	public static function begin(vorbis:Dynamic, downsample:Int):WaveformStreamBuilder
	{
		var b = new WaveformStreamBuilder();
		b.done = true;
		return b;
	}
	public function step(maxBytes:Int):Bool return false;
	public function finish():FlxWaveformBuffer return null;
	#end
}

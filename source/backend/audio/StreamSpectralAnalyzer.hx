package backend.audio;

import flixel.FlxG;
import funkin.vis.dsp.RecentPeakFinder;
import funkin.vis.dsp.SpectralAnalyzer;
import grig.audio.FFT;
import grig.audio.FFTVisualization;
import haxe.io.Bytes;
import lime.media.AudioBuffer;
import lime.media.AudioSource;
#if lime_vorbis
import lime.media.vorbis.VorbisFile;
#end
import lime.utils.UInt8Array;

/**
 * 流式音频的频谱分析器。
 *
 * 流式播放的 AudioBuffer 没有完整 PCM（data 为空），原版 SpectralAnalyzer 无法工作。
 * 这里另开一个 Vorbis 解码句柄，按当前歌曲播放位置顺序解码约 1 秒的 PCM 窗口，
 * 再按与 SpectralAnalyzer 相同的 FFT / 寻峰 / 限速逻辑产出电平条，
 * 因此播放仍然走流式，频谱也能正常驱动。
 *
 * 对外 API（fftN / minDb / maxDb / getLevels）与 SpectralAnalyzer 兼容，可直接替换。
 */
class StreamSpectralAnalyzer extends SpectralAnalyzer
{
	static inline var BYTES_PER_SAMPLE:Int = 2;
	static inline var DB_RANGE:Int = 16;
	/** 一次解码的 PCM 窗口长度：至少 1 秒，且不小于 FFT 长度 */
	static inline var MIN_WINDOW_SAMPLES:Int = 8192;

	var myBarCount:Int;
	var myMaxDelta:Float;
	var myPeakHold:Int;

	var path:String;
	#if lime_vorbis
	var vorbis:VorbisFile;
	#else
	var vorbis:Dynamic;
	#end
	var channels:Int = 2;
	var sampleRate:Int = 44100;

	var pcm:Bytes;
	var windowSamples:Int = 0;
	/** pcm[0] 对应的全局采样帧（按 timeTell 估算） */
	var pcmStartSample:Int = -1;
	/** 已解码的采样帧数（每声道） */
	var pcmSamples:Int = 0;
	var eof:Bool = false;

	var myFft:FFT;
	var myFftN:Int = -1;
	var myVis:FFTVisualization;
	var myBlackman:Array<Float> = [];
	var myBarHistories:Array<RecentPeakFinder> = [];

	public function new(path:String, barCount:Int, maxDelta:Float = 0.01, peakHold:Int = 30)
	{
		// 基类构造需要一个真实 AudioSource 来建 LimeAudioClip。
		// 给一个 4 字节静音缓冲即可；实际分析全部走本类另开的 Vorbis 句柄。
		#if lime
		var dummyBuffer:AudioBuffer = new AudioBuffer();
		dummyBuffer.channels = 1;
		dummyBuffer.sampleRate = 44100;
		dummyBuffer.bitsPerSample = 16;
		dummyBuffer.data = new UInt8Array(Bytes.alloc(4));
		var dummySource:AudioSource = new AudioSource(dummyBuffer);
		super(dummySource, barCount, maxDelta, peakHold);
		try dummySource.dispose() catch (e:Dynamic) {}
		#else
		super(null, barCount, maxDelta, peakHold);
		#end

		this.path = path;
		this.myBarCount = barCount;
		this.myMaxDelta = maxDelta;
		this.myPeakHold = peakHold;
		this.myVis = new FFTVisualization();

		#if (lime && lime_vorbis && !html5)
		try
		{
			this.vorbis = VorbisFile.fromFile(path);
			if (this.vorbis != null)
			{
				var info = this.vorbis.info();
				if (info != null)
				{
					if (info.channels > 0) this.channels = info.channels;
					if (info.rate > 0) this.sampleRate = info.rate;
				}
			}
		}
		catch (e:Dynamic)
		{
			this.vorbis = null;
		}
		#end

		this.windowSamples = Std.int(Math.max(sampleRate, MIN_WINDOW_SAMPLES));
	}

	override public function getLevels(?levels:Array<funkin.vis.dsp.SpectralAnalyzer.Bar>):Array<funkin.vis.dsp.SpectralAnalyzer.Bar>
	{
		if (levels == null) levels = [];

		if (vorbis == null || FlxG.sound.music == null)
			return ensureEmptyLevels(levels);

		var timeMs:Float = FlxG.sound.music.time;
		if (timeMs <= 0 || !FlxG.sound.music.playing)
			return ensureEmptyLevels(levels); // 暂停/未开始：给等长 0 值，避免 Lua 取到 nil

		ensureFft();

		var target:Int = Std.int(timeMs / 1000 * sampleRate);
		if (!ensureWindow(target, fftN))
			return ensureEmptyLevels(levels);

		var byteOffset:Int = (target - pcmStartSample) * channels * BYTES_PER_SAMPLE;
		var wanted:Int = fftN * channels * BYTES_PER_SAMPLE;
		var available:Int = pcmSamples * channels * BYTES_PER_SAMPLE - byteOffset;
		if (available <= 0)
			return ensureEmptyLevels(levels);

		var segment:Bytes = pcm.sub(byteOffset, Std.int(Math.min(wanted, available)));
		var signal:Array<Float> = decodeSignal(segment);

		// 与 SpectralAnalyzer 保持一致：多声道按 0.7 混合后乘 Blackman 窗
		if (channels > 1)
		{
			var mixed:Array<Float> = [];
			mixed.resize(Std.int(signal.length / channels));
			for (i in 0...mixed.length)
			{
				var value:Float = 0;
				for (c in 0...channels)
					value += 0.7 * signal[i * channels + c];
				mixed[i] = value * myBlackman[i];
			}
			signal = mixed;
		}

		var freqs:Array<Float> = myFft.calcFreq(signal);
		var bars:Array<Int> = myVis.makeLogGraph(freqs, myBarCount + 1, Std.int(maxDb - minDb), DB_RANGE);

		if (bars.length - 1 > myBarHistories.length)
			myBarHistories.resize(bars.length - 1);

		levels.resize(bars.length - 1);
		for (i in 0...bars.length - 1)
		{
			if (myBarHistories[i] == null) myBarHistories[i] = new RecentPeakFinder(myPeakHold > 0 ? myPeakHold : 30);

			var history:RecentPeakFinder = myBarHistories[i];
			var value:Float = bars[i] / DB_RANGE;

			// 与基类相同的 slew limiting，避免柱子瞬间跳变
			var lastValue:Float = history.lastValue;
			if (myMaxDelta > 0.0)
			{
				var delta:Float = value - lastValue;
				if (delta > myMaxDelta) delta = myMaxDelta;
				else if (delta < -myMaxDelta) delta = -myMaxDelta;
				value = lastValue + delta;
			}
			history.push(value);

			var recentPeak:Float = history.peak;
			if (levels[i] != null)
			{
				levels[i].value = value;
				levels[i].peak = recentPeak;
			}
			else levels[i] = {value: value, peak: recentPeak};
		}

		return levels;
	}

	/** 分析尚未就绪时返回等长的 0 值数组，保持与正常运行时的 API 形状一致。 */
	function ensureEmptyLevels(levels:Array<funkin.vis.dsp.SpectralAnalyzer.Bar>):Array<funkin.vis.dsp.SpectralAnalyzer.Bar>
	{
		if (levels.length != myBarCount)
		{
			levels.resize(myBarCount);
			for (i in 0...myBarCount)
				if (levels[i] == null) levels[i] = {value: 0.0, peak: 0.0};
		}
		return levels;
	}

	function ensureFft():Void
	{
		if (myFft != null && myFftN == fftN) return;

		myFftN = fftN;
		myFft = new FFT(fftN);
		myBlackman.resize(fftN);
		for (i in 0...fftN)
			myBlackman[i] = 0.42 - 0.50 * Math.cos(2 * Math.PI * i / (fftN - 1)) + 0.08 * Math.cos(4 * Math.PI * i / (fftN - 1));
	}

	function decodeSignal(data:Bytes):Array<Float>
	{
		var signal:Array<Float> = [];
		var count:Int = Std.int(data.length / BYTES_PER_SAMPLE);
		signal.resize(count);
		for (i in 0...count)
		{
			// haxe.io.Bytes 只有 getUInt16，这里手动转回有符号 16-bit
			var raw:Int = data.getUInt16(i * BYTES_PER_SAMPLE);
			if (raw >= 0x8000) raw -= 0x10000;
			signal[i] = raw / 32767.0;
		}
		return signal;
	}

	/**
	 * 确保 pcm 窗口覆盖 [target, target + need)。
	 * 顺序播放时只在窗口尾部按需补数据；只有回退/大跳才重新 seek。
	 */
	function ensureWindow(target:Int, need:Int):Bool
	{
		if (vorbis == null || target < 0) return false;
		if (need > windowSamples) return false;

		if (pcm == null)
			pcm = Bytes.alloc(windowSamples * channels * BYTES_PER_SAMPLE);

		if (pcmStartSample < 0 || target < pcmStartSample)
		{
			seekTo(target);
		}
		else if (target + need > pcmStartSample + pcmSamples)
		{
			var shift:Int = target - pcmStartSample;
			if (shift > 0 && shift < pcmSamples)
			{
				// 丢弃已经用不到的旧数据，把剩余音频前移，腾出空间继续顺序解码
				var remain:Int = pcmSamples - shift;
				pcm.blit(0, pcm, shift * channels * BYTES_PER_SAMPLE, remain * channels * BYTES_PER_SAMPLE);
				pcmStartSample = target;
				pcmSamples = remain;
			}
			else if (shift >= pcmSamples)
			{
				// 跳得太远，直接重新定位
				seekTo(target);
			}
		}

		fillTo(target + need);
		return target >= pcmStartSample && target + need <= pcmStartSample + pcmSamples;
	}

	function seekTo(sample:Int):Void
	{
		eof = false;
		pcmSamples = 0;

		// 略微提前，保证 seek 落在目标之前，避免 timeTell 偏后导致每帧重复 seek
		var seconds:Float = Math.max(0, sample / sampleRate - 0.05);
		try
		{
			vorbis.timeSeek(seconds);
			pcmStartSample = Std.int(vorbis.timeTell() * sampleRate);
		}
		catch (e:Dynamic)
		{
			// seek 失败时按请求位置继续，后续覆盖率检查会自然返回上一帧
			pcmStartSample = sample;
		}
	}

	function fillTo(endSample:Int):Void
	{
		while (!eof && pcmStartSample + pcmSamples < endSample)
		{
			var freeSamples:Int = windowSamples - pcmSamples;
			if (freeSamples <= 0) break;

			var offsetBytes:Int = pcmSamples * channels * BYTES_PER_SAMPLE;
			// 单次最多读 48KB，避免一次 CFFI 调用长时间占住主线程
			var wantBytes:Int = Std.int(Math.min(freeSamples * channels * BYTES_PER_SAMPLE, 48 * 1024));
			var got:Int = 0;
			try
			{
				got = vorbis.read(pcm, offsetBytes, wantBytes);
			}
			catch (e:Dynamic)
			{
				eof = true;
				break;
			}

			if (got <= 0)
			{
				eof = true;
				break;
			}
			pcmSamples += Std.int(got / (channels * BYTES_PER_SAMPLE));
		}
	}

	/** 释放分析用的 Vorbis 句柄；PlayState 销毁时必须调用。 */
	public function dispose():Void
	{
		if (vorbis != null)
		{
			try vorbis.clear() catch (e:Dynamic) {}
			vorbis = null;
		}
		pcm = null;
	}
}

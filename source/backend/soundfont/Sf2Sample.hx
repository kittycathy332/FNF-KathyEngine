package backend.soundfont;

import haxe.ds.Vector;
import haxe.io.Bytes;

/**
 *  SoundFont2 采样头 + 按需解码的采样数据。
 *
 *  ----------------------------------------------------------------
 *  本文件是 spessasynth_core 4.4.12 的 Haxe 改写版。
 *  上游：https://github.com/spessasus/spessasynth_core
 *  上游版权归原作者 spessasus 所有，以 Apache License 2.0 授权；
 *  本文件同样以 Apache License 2.0 提供。
 *  对应的上游源文件：src/soundbank/basic_soundbank/basic_sample.ts
 *  （SF3 的 Vorbis 解码部分尚未移植）
 *  ----------------------------------------------------------------
 *
 *  smpl 主数据块是全库共享的一大块字节，单个 Sf2Sample 只记自己的区间。
 *  解码结果缓存在 data 里：一个 GM 音色库动辄上千万个采样点，
 *  全部转成 Float 会吃掉上百 MB，而一首曲子通常只用到几十个音色。
 */
class Sf2Sample
{
	public var name:String;
	public var sampleRate:Int;
	/** 采样原始音高（MIDI 音符号） */
	public var key:Int;
	/** 音分修正，-128..127 */
	public var pitchCorrection:Float;
	/** 立体声对侧采样下标，0 表示无 */
	public var linkedIndex:Int;
	/** 采样类型位：1 单声道 / 2 右 / 4 左 / 8 链接 / 16 SF3 压缩 */
	public var type:Int;

	/** 在 smpl 池中的采样点下标 */
	public var start:Int;
	public var end:Int;
	/** 循环点，相对 start 的采样点数 */
	public var loopStart:Int;
	public var loopEnd:Int;

	/** SF3（Vorbis 压缩）样本，阶段 4 才支持解码 */
	public var compressed:Bool;

	/** 解码后的 16bit 整数采样值（-32768..32767）；未解码时为 null */
	public var data:Vector<Int>;

	var pool:Bytes;
	var poolOffset:Int;
	var decoded:Bool = false;

	public function new(name:String, sampleRate:Int, key:Int, pitchCorrection:Float, linkedIndex:Int, type:Int, start:Int, end:Int,
		loopStart:Int, loopEnd:Int, compressed:Bool, pool:Bytes, poolOffset:Int)
	{
		this.name = name;
		this.sampleRate = sampleRate < 1 ? 44100 : sampleRate;
		this.key = key;
		this.pitchCorrection = pitchCorrection;
		this.linkedIndex = linkedIndex;
		this.type = type;
		this.start = start;
		this.end = end;
		this.loopStart = loopStart;
		this.loopEnd = loopEnd;
		this.compressed = compressed;
		this.pool = pool;
		this.poolOffset = poolOffset;
	}

	public var length(get, never):Int;

	inline function get_length():Int
	{
		var n = end - start;
		return n > 0 ? n : 0;
	}

	/**
	 *  估算开头 window 个采样点的峰值（0..32767）。
	 *
	 *  给“按音色库响度校准增益”用：不建解码缓存，直接从 smpl 池里读字节，
	 *  几十个采样扫下来也就几毫秒，Android 上也不会因为临时分配几十 MB 被回收。
	 */
	public function peakIn(window:Int):Int
	{
		if (compressed)
			return 0;
		var n = length;
		if (n <= 0)
			return 0;
		if (window > 0 && window < n)
			n = window;
		if (poolOffset + n * 2 > pool.length)
			n = (pool.length - poolOffset) >> 1;
		var best = 0;
		var o = poolOffset;
		for (i in 0...n)
		{
			var v = pool.get(o) | (pool.get(o + 1) << 8);
			if (v > 32767)
				v -= 65536;
			var a = v < 0 ? -v : v;
			if (a > best)
				best = a;
			o += 2;
		}
		return best;
	}

	/**
	 *  解码采样为 16bit 整数（-32768..32767）。重复调用只解一次。
	 *
	 *  这里刻意不用 Float 存：hxcpp 的 Float 是 double，等于把音色库的内存放大四倍，
	 *  几十 MB 的 GM 库解完就是上百 MB，Android 上很容易被系统回收。
	 *  整数存储只放大一倍，代价是热路径里多一次 int -> double 转换。
	 */
	public function decode():Vector<Int>
	{
		if (decoded)
			return data;
		decoded = true;
		if (compressed)
			throw 'SF2: 采样 "$name" 是 SF3 Vorbis 压缩格式，当前阶段尚未支持';

		var n = length;
		if (n <= 0 || poolOffset + n * 2 > pool.length)
		{
			data = new Vector<Int>(0);
			return data;
		}

		var out = new Vector<Int>(n);
		var p = pool;
		var o = poolOffset;
		for (i in 0...n)
		{
			var lo = p.get(o);
			var hi = p.get(o + 1);
			var v = lo | (hi << 8);
			if (v > 32767)
				v -= 65536;
			out[i] = v;
			o += 2;
		}
		data = out;
		return data;
	}
}

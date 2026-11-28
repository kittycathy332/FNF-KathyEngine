package backend.midi;

/**
 *  可视化用的简易频谱分析。
 *
 *  Hann 窗 + radix-2 复数 FFT（2048 点），再把结果按对数频率分成若干段、每段取最大幅度。
 *  只服务柱状可视化，不追求测量精度；表全部静态缓存，20Hz 刷新几乎没有开销。
 */
class Spectrum
{
	public static inline var FFT_SIZE:Int = 2048;

	static var window:Array<Float>;
	static var cosTab:Array<Float>;
	static var sinTab:Array<Float>;
	static var rev:Array<Int>;
	static var re:Array<Float>;
	static var im:Array<Float>;

	public static function ensureTables():Void
	{
		if (window != null)
			return;

		window = new Array<Float>();
		for (i in 0...FFT_SIZE)
			window.push(0.5 - 0.5 * Math.cos(2 * Math.PI * i / (FFT_SIZE - 1)));

		// 位反转表
		var bits = 0;
		while ((1 << bits) < FFT_SIZE)
			bits++;
		rev = new Array<Int>();
		for (i in 0...FFT_SIZE)
		{
			var r = 0;
			for (b in 0...bits)
				if ((i & (1 << b)) != 0)
					r |= 1 << (bits - 1 - b);
			rev.push(r);
		}

		// 旋转因子只存半圈，后半圈符号相反
		cosTab = new Array<Float>();
		sinTab = new Array<Float>();
		for (i in 0...(FFT_SIZE >> 1))
		{
			cosTab.push(Math.cos(2 * Math.PI * i / FFT_SIZE));
			sinTab.push(Math.sin(2 * Math.PI * i / FFT_SIZE));
		}

		re = [for (i in 0...FFT_SIZE) 0.0];
		im = [for (i in 0...FFT_SIZE) 0.0];
	}

	/**
	 *  分析 samples（长度 FFT_SIZE），结果写入 out（长度 bands，每个值 0..1）。
	 *  @param minHz 最低频段下界
	 *  @param maxHz 最高频段上界，超过奈奎斯特频率的 90% 时自动压低
	 */
	public static function analyze(samples:Array<Float>, sampleRate:Int, bands:Int, out:Array<Float>, minHz:Float = 40, maxHz:Float = 16000):Void
	{
		ensureTables();

		for (i in 0...FFT_SIZE)
		{
			re[i] = samples[i] * window[i];
			im[i] = 0;
		}

		// 位反转重排
		for (i in 0...FFT_SIZE)
		{
			var j = rev[i];
			if (j > i)
			{
				var t = re[i];
				re[i] = re[j];
				re[j] = t;
			}
		}

		// 蝶形运算（复数 FFT，旋转因子 e^-j2πkn/N）
		var size = 2;
		while (size <= FFT_SIZE)
		{
			var half = size >> 1;
			var step = Std.int(FFT_SIZE / size);
			var base = 0;
			while (base < FFT_SIZE)
			{
				for (k in 0...half)
				{
					var ang = k * step;
					var wr = cosTab[ang];
					var wi = -sinTab[ang];
					var a = base + k;
					var b = a + half;
					var tr = re[b] * wr - im[b] * wi;
					var ti = re[b] * wi + im[b] * wr;
					re[b] = re[a] - tr;
					im[b] = im[a] - ti;
					re[a] += tr;
					im[a] += ti;
				}
				base += size;
			}
			size <<= 1;
		}

		// 对数分频：每段取范围内最大幅度，再折算成 -60..0dB 的 0..1
		var nyquist = sampleRate * 0.5;
		if (maxHz > nyquist * 0.9)
			maxHz = nyquist * 0.9;
		var binHz = sampleRate / FFT_SIZE;
		var ratio = Math.pow(maxHz / minHz, 1.0 / bands);
		var norm = 2.0 / FFT_SIZE;

		for (b in 0...bands)
		{
			var lo = minHz * Math.pow(ratio, b);
			var hi = lo * ratio;
			var b0 = Std.int(lo / binHz);
			var b1 = Std.int(hi / binHz);
			if (b1 <= b0)
				b1 = b0 + 1;
			if (b0 < 1)
				b0 = 1;
			if (b1 > FFT_SIZE >> 1)
				b1 = FFT_SIZE >> 1;

			var peak = 0.0;
			for (i in b0...b1)
			{
				var mag = Math.sqrt(re[i] * re[i] + im[i] * im[i]) * norm;
				if (mag > peak)
					peak = mag;
			}
			var db = 20 * Math.log(peak + 1e-7) / 2.302585092994046;
			var v = (db + 60) / 60;
			if (v < 0)
				v = 0;
			else if (v > 1)
				v = 1;
			out[b] = v;
		}
	}
}


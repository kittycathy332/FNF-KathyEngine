package backend.soundfont;

import haxe.ds.Vector;
import backend.soundfont.Sf2Bank.Sf2VoiceZone;

/**
 *  单个 SoundFont 采样器声部。
 *
 *  ----------------------------------------------------------------
 *  本文件是 spessasynth_core 4.4.12 的 Haxe 改写版。
 *  上游：https://github.com/spessasus/spessasynth_core
 *  上游版权归原作者 spessasus 所有，以 Apache License 2.0 授权；
 *  本文件同样以 Apache License 2.0 提供。
 *  对应的上游源文件：src/synthesizer/audio_engine/voice/voice.ts
 *  + volume_envelope.ts + modulation_envelope.ts + voice_filter.ts
 *  + wavetable_oscillator/linear.ts
 *  ----------------------------------------------------------------
 *
 *  相对上游的改动：把“按块计算”改成了逐采样计算：块大小从 2048 换成 1，代码简单很多，
 *  也顺带消掉了块内增益台阶（上游用块内线性插值补，这里直接就是曲线）。
 *
 *  一个声部 = 一段采样播放 + 一条音量包络 + 一个 RBJ 低通。
 *  没有调制包络 / LFO / 效果发送，那些属于后续阶段。
 *
 *  所有时间量都以“输出采样点”为单位，换算在 note on 时一次算好，
 *  热路径里没有 Math.pow、没有除法（除法只在包络的几个阶段里出现）。
 */
class Sf2Voice
{
	/** 引擎静音阈值：96 dB（FluidSynth 惯例） */
	public static inline var CB_SILENCE:Float = 960;
	/** 感知静音阈值：90 dB，到这儿就可以回收声部了 */
	public static inline var PERCEIVED_CB_SILENCE:Float = 900;
	/** ln(10)，Haxe 的 Math 没有 LN10 常量 */
	public static inline var LN10:Float = 2.302585092994046;

	/** 0..960 cB 的线性增益查表，避免每采样调用 Math.pow */
	static var cbTable:Vector<Float>;
	/** 调制包络的凸曲线查表（0..1，1001 项），与 spessasynth 的 CONVEX_ATTACK 一致 */
	static var convexTable:Vector<Float>;

	public static function ensureTables():Void
	{
		if (cbTable != null)
			return;
		var table = new Vector<Float>(961);
		for (i in 0...961)
			table[i] = Math.pow(10, -i / 200);
		cbTable = table;

		// FluidSynth gen_conv.c 的 convex 曲线：1 - (-400/960)·log10(x)，clamp 到 [0,1]
		var cv = new Vector<Float>(1001);
		cv[0] = 0;
		for (i in 1...1001)
		{
			var x = -(400.0 / 960.0) * Math.log(i / 1000.0) / LN10;
			if (x > 1)
				x = 1;
			else if (x < 0)
				x = 0;
			cv[i] = 1 - x;
		}
		convexTable = cv;
	}

	/** 凸曲线：0 -> 0，1 -> 1，上升很快 */
	public static inline function convexAt(frac:Float):Float
	{
		var i = Std.int(frac * 1000);
		if (i <= 0)
			return 0;
		if (i >= 1000)
			return 1;
		return convexTable[i];
	}

	/** cB 衰减 -> 线性增益，输入超出 [0,960] 时钳制 */
	public static inline function cbToGain(cb:Float):Float
	{
		var i = Std.int(cb);
		if (i <= 0)
			return 1;
		if (i > 960)
			i = 960;
		return cbTable[i];
	}

	/** timecents -> 采样点数；-32768 视为瞬时，低于 -12000 按 -12000 处理（SF2/SFe 规定） */
	public static function timecentsToSamples(tc:Float, sampleRate:Int):Int
	{
		if (tc <= -32768)
			return 0;
		if (tc < -12000)
			tc = -12000;
		return Std.int(Math.pow(2, tc / 1200) * sampleRate);
	}

	/** timecents -> 采样点数，不做下限裁剪（键位缩放可能把值推到表外） */
	public static function rawTimecentsToSamples(tc:Float, sampleRate:Int):Int
	{
		if (tc <= -32768)
			return 0;
		var s = Math.pow(2, tc / 1200) * sampleRate;
		if (s < 1)
			return 0;
		return Std.int(s);
	}

	/** 绝对音分 -> Hz（A4 = 6900 音分 = 440Hz） */
	public static inline function absCentsToHz(cents:Float):Float
	{
		return 440.0 * Math.pow(2, (cents - 6900) / 1200);
	}

	/**
	 *  MIDI 7bit 值 -> 衰减 cB。
	 *  即 SF2 默认调制器“力度/音量/表情 -> initialAttenuation”的 concave 曲线：
	 *  量程 960 cB，中心点 64 恰好 -12 dB（FluidSynth 的 fluid_concave）。
	 */
	public static function valueToAttenCb(v:Int):Float
	{
		if (v >= 127)
			return 0;
		if (v <= 0)
			return CB_SILENCE;
		var ratio = v <= 64 ? v / 128.0 : 0.5 + 0.5 * (v - 64) / 63.0;
		return -400 * Math.log(ratio) / LN10;
	}

	// ------------------------------------------------------------ 声部状态

	public var active:Bool = true;
	public var channel:Int = 0;
	public var note:Int = 0;
	/** 声部起始的绝对采样点 */
	public var start:Int = 0;
	/** 释放（Note Off）的绝对采样点，-1 表示尚未释放 */
	public var releaseStart:Int = -1;
	/** 被延音踏板按住：Note Off 只做标记，踏板抬起才真正释放 */
	public var heldByPedal:Bool = false;
	/** 排他类（踩镲等），同通道同组的新音符会掐掉旧声部 */
	public var exclusiveClass:Int = 0;
	/** 排他类抢占：释放时间强制缩短到几乎瞬时 */
	public var fastRelease:Bool = false;

	/** 生效键位（可被 keyNum 生成器覆盖） */
	public var targetKey:Int = 60;
	/** 外部音高调制（弯音），1 = 不改变 */
	public var tuneRatio:Float = 1;

	/** 音色自身衰减（initialAttenuation + 力度 + 滤波器 Q 补偿），note on 时固定 */
	public var ampGain:Float = 1;
	/** 通道音量 / 表情带来的增益，控制器变化时更新 */
	public var chanGain:Float = 1;
	/** 左 / 右声道的声像增益（等功率，pan=0 时各 0.707） */
	public var panL:Float = 0.70710678;
	public var panR:Float = 0.70710678;
	/** 音色自带的声像（-500..500），CC10 变化时要以它为基准重算 */
	public var basePan:Float = 0;

	// ---- 采样播放 ----
	var data:Vector<Int>;
	var cursor:Float = 0;
	/** 每输出采样前进的采样点数（含音高换算） */
	var step:Float = 1;
	var endPos:Int = 0;
	var loopStartPos:Int = 0;
	var loopEndPos:Int = 0;
	var loopLen:Int = 0;
	var looping:Bool = false;
	/** 采样循环模式：0 不循环 / 1 循环 / 2 释放后开始 / 3 循环到释放 / 4 交替 */
	var mode:Int = 0;
	var altLoop:Bool = false;
	var turn:Float = 0;

	// ---- 音量包络 ----
	var delayEnd:Int = 0;
	var attackEnd:Int = 0;
	var attackDur:Int = 0;
	var holdEnd:Int = 0;
	var decayEnd:Int = 0;
	var decayDur:Int = 0;
	var sustainCb:Float = 0;
	var sustainGain:Float = 1;
	var envTime:Int = 0;
	var inRelease:Bool = false;
	var relCb:Float = 0;
	var relDurCb:Float = 0;
	var relDur:Float = 1;
	var relTime:Int = 0;
	var releaseSamples:Int = 0;
	/** 输出采样率，释放阶段换算“排他类瞬时释放”时要用 */
	var outRate:Int = 44100;

	// ---- 调制包络（改滤波器截止 / 音高）----
	var mDelayEnd:Int = 0;
	var mAttackEnd:Int = 0;
	var mAttackDur:Int = 0;
	var mHoldEnd:Int = 0;
	var mDecayEnd:Int = 0;
	var mDecayDur:Int = 0;
	var mSustain:Float = 1;
	var mInRelease:Bool = false;
	var mRelStart:Float = 0;
	var mRelDur:Float = 1;
	var mReleaseSamples:Int = 0;
	/** modEnvToFilterFc / modEnvToPitch，都是 0 时整条调制包络可以跳过 */
	var modToFc:Int = 0;
	var modToPitch:Int = 0;
	var baseFilterCents:Float = 13500;
	var filterQ:Float = 0;
	/** 调制包络对播放步长的当前倍率 */
	var modStepMul:Float = 1;
	/** 上一次重算滤波系数的采样点，避免每采样都算 sin/cos */
	var lastModTick:Int = -1;

	// ---- 滤波 ----
	var filterOn:Bool = false;
	var fa0:Float = 0;
	var fa1:Float = 0;
	var fa2:Float = 0;
	var fa3:Float = 0;
	var fa4:Float = 0;
	var fx1:Float = 0;
	var fx2:Float = 0;
	var fy1:Float = 0;
	var fy2:Float = 0;

	function new() {}

	/**
	 *  按区域生成一个声部。生成器的读取顺序、默认值、裁剪都按 SF2 2.04 走。
	 *  @param startSample 声部起始绝对采样点（未来事件允许提前建声部）
	 */
	public static function create(zone:Sf2VoiceZone, note:Int, velocity:Int, startSample:Int, sampleRate:Int):Sf2Voice
	{
		ensureTables();
		var v = new Sf2Voice();
		var g = zone.gens;
		var sample = zone.sample;
		v.start = startSample;
		v.note = note;
		v.outRate = sampleRate;

		var data = sample.decode();
		v.data = data;
		if (data.length < 2)
		{
			v.active = false;
			return v;
		}

		// ---- 键位 / 力度覆盖 ----
		var rootKey = sample.key;
		var rootGen = Gen.orDefault(g, Gen.OVERRIDING_ROOT_KEY);
		if (rootGen >= 0)
			rootKey = rootGen;

		var targetKey = note;
		var keyGen = Gen.orDefault(g, Gen.KEYNUM);
		if (keyGen >= 0)
			targetKey = keyGen;
		v.targetKey = targetKey;

		var vel = velocity;
		var velGen = Gen.orDefault(g, Gen.VELOCITY);
		if (velGen >= 0)
			vel = velGen;

		// ---- 音高 ----
		var scale = Gen.orDefault(g, Gen.SCALE_TUNING);   // 音分 / 键
		var coarse = Gen.orDefault(g, Gen.COARSE_TUNE);   // 半音
		var fine = Gen.orDefault(g, Gen.FINE_TUNE);       // 音分
		var cents = (targetKey - rootKey) * scale + coarse * 100.0 + fine + sample.pitchCorrection;
		v.step = (sample.sampleRate / sampleRate) * Math.pow(2, cents / 1200);

		// ---- 采样区间与循环点 ----
		var n = data.length;
		var startOff = Gen.orDefault(g, Gen.START_ADDRS_OFFSET) + Gen.orDefault(g, Gen.START_ADDRS_COARSE_OFFSET) * 32768;
		var endOff = Gen.orDefault(g, Gen.END_ADDRS_OFFSET) + Gen.orDefault(g, Gen.END_ADDRS_COARSE_OFFSET) * 32768;
		var lsOff = Gen.orDefault(g, Gen.STARTLOOP_ADDRS_OFFSET) + Gen.orDefault(g, Gen.STARTLOOP_ADDRS_COARSE_OFFSET) * 32768;
		var leOff = Gen.orDefault(g, Gen.ENDLOOP_ADDRS_OFFSET) + Gen.orDefault(g, Gen.ENDLOOP_ADDRS_COARSE_OFFSET) * 32768;

		var spos = clampInt(startOff, 0, n - 1);
		var epos = clampInt(n + endOff, 0, n);
		var lstart = clampInt(sample.loopStart + lsOff, 0, n);
		var lend = clampInt(sample.loopEnd + leOff, 0, n);
		if (lend < lstart)
		{
			var tmp = lstart;
			lstart = lend;
			lend = tmp;
		}

		v.cursor = spos;
		v.endPos = epos;
		v.loopStartPos = lstart;
		v.loopEndPos = lend;
		if (epos <= spos)
		{
			v.active = false;
			return v;
		}

		v.mode = Gen.orDefault(g, Gen.SAMPLE_MODES);
		var loopLen = lend - lstart;
		var wantLoop = (v.mode == 1 || v.mode == 3 || v.mode == 4) && loopLen > 0;
		v.looping = wantLoop;
		if (wantLoop)
		{
			if (v.mode == 4 && loopLen > 1)
			{
				// 交替循环：把折返点之后的路程也算进循环长度，读取时镜像下标
				v.altLoop = true;
				v.turn = lend - 1;
				v.loopLen = (loopLen - 1) * 2;
				v.loopEndPos = lstart + v.loopLen;
			}
			else
				v.loopLen = loopLen;
		}

		// ---- 振幅 ----
		var atten:Float = Gen.orDefault(g, Gen.INITIAL_ATTENUATION);   // 解析时已换算成真 cB
		atten += valueToAttenCb(vel);
		var q = Gen.orDefault(g, Gen.INITIAL_FILTER_Q);
		// 滤波器 Q 带来的一半谐振增益衰减（SFe 4.0 §7.1.1），10^(-q/400) 换成 cB 就是 q/2
		if (q > 0)
			atten += q / 2;
		// 采样数据是 16bit 整数，这里顺手把它折算进增益，热路径就不用每采样除一次
		v.ampGain = Math.pow(10, -atten / 200) / 32768.0;

		// ---- 低通 ----
		var fc:Float = Gen.orDefault(g, Gen.INITIAL_FILTER_FC);
		v.modToFc = Gen.orDefault(g, Gen.MOD_ENV_TO_FILTER_FC);
		v.modToPitch = Gen.orDefault(g, Gen.MOD_ENV_TO_PITCH);
		v.baseFilterCents = fc;
		v.filterQ = q;
		// modEnvToFilterFc 为负时从默认截止点往下扫，所以也得开滤波器
		if (fc < 13500 || q > 0 || v.modToFc != 0)
			v.setupFilter(fc, q, sampleRate);

		v.initEnvelope(g, targetKey, sampleRate);
		v.initModEnvelope(g, targetKey, sampleRate);
		return v;
	}

	inline static function clampInt(v:Int, lo:Int, hi:Int):Int
	{
		if (v < lo)
			return lo;
		if (v > hi)
			return hi;
		return v;
	}

	function initEnvelope(g:Array<Int>, key:Int, sampleRate:Int):Void
	{
		sustainCb = Gen.orDefault(g, Gen.SUSTAIN_VOL_ENV);
		if (sustainCb > CB_SILENCE)
			sustainCb = CB_SILENCE;
		if (sustainCb < 0)
			sustainCb = 0;
		sustainGain = cbToGain(sustainCb);

		delayEnd = timecentsToSamples(Gen.orDefault(g, Gen.DELAY_VOL_ENV), sampleRate);
		attackDur = timecentsToSamples(Gen.orDefault(g, Gen.ATTACK_VOL_ENV), sampleRate);
		attackEnd = attackDur + delayEnd;

		// decay / release 的时间定义是“衰减到 -100dB 的总时长”，
		// 按实际要走的衰减量比例缩短（SF2 2.04 第 8.1.3 节注）
		var keyDecay = (60 - key) * Gen.orDefault(g, Gen.KEYNUM_TO_VOL_ENV_DECAY);
		decayDur = rawTimecentsToSamples(Gen.orDefault(g, Gen.DECAY_VOL_ENV) + keyDecay, sampleRate);
		decayDur = Std.int(decayDur * (sustainCb / CB_SILENCE));

		var keyHold = (60 - key) * Gen.orDefault(g, Gen.KEYNUM_TO_VOL_ENV_HOLD);
		var holdTc = Gen.orDefault(g, Gen.HOLD_VOL_ENV);
		var holdSamples = holdTc <= -32768 ? 0 : rawTimecentsToSamples(Math.max(-12000, holdTc) + keyHold, sampleRate);
		holdEnd = holdSamples + attackEnd;
		decayEnd = decayDur + holdEnd;

		var releaseTc = Gen.orDefault(g, Gen.RELEASE_VOL_ENV);
		releaseSamples = rawTimecentsToSamples(Math.max(-7200, releaseTc), sampleRate);
	}

	/** 调制包络：SF2 的第二个包络，通常用来扫滤波器（铜管、萨克斯、FX 靠它出声） */
	function initModEnvelope(g:Array<Int>, key:Int, sampleRate:Int):Void
	{
		// sustainModEnv 是 0..1000 的千分比，包络电平 = 1 - sustain/1000
		mSustain = 1 - Gen.orDefault(g, Gen.SUSTAIN_MOD_ENV) / 1000.0;
		if (mSustain < 0)
			mSustain = 0;
		else if (mSustain > 1)
			mSustain = 1;

		mDelayEnd = timecentsToSamples(Gen.orDefault(g, Gen.DELAY_MOD_ENV), sampleRate);
		mAttackDur = timecentsToSamples(Gen.orDefault(g, Gen.ATTACK_MOD_ENV), sampleRate);
		mAttackEnd = mAttackDur + mDelayEnd;

		var keyDecay = (60 - key) * Gen.orDefault(g, Gen.KEYNUM_TO_MOD_ENV_DECAY);
		mDecayDur = rawTimecentsToSamples(Gen.orDefault(g, Gen.DECAY_MOD_ENV) + keyDecay, sampleRate);
		// decay 时间定义为 100% -> 0%，按实际要走到的 sustain 电平折算
		mDecayDur = Std.int(mDecayDur * (1 - mSustain));

		var keyHold = (60 - key) * Gen.orDefault(g, Gen.KEYNUM_TO_MOD_ENV_HOLD);
		var holdTc = Gen.orDefault(g, Gen.HOLD_MOD_ENV);
		var holdSamples = holdTc <= -32768 ? 0 : rawTimecentsToSamples(Math.max(-12000, holdTc) + keyHold, sampleRate);
		mHoldEnd = holdSamples + mAttackEnd;
		mDecayEnd = mDecayDur + mHoldEnd;

		var releaseTc = Gen.orDefault(g, Gen.RELEASE_MOD_ENV);
		mReleaseSamples = rawTimecentsToSamples(Math.max(-7200, releaseTc), sampleRate);
	}

	/** 调制包络在“声部内相对时间 t”的取值（0..1） */
	function modEnvValue(t:Int):Float
	{
		if (mInRelease && t >= releaseStart - start)
		{
			var elapsed = (t - (releaseStart - start)) / mRelDur;
			var v = mRelStart * (1 - elapsed);
			return v < 0 ? 0 : v;
		}
		if (t < mDelayEnd)
			return 0;
		if (t < mAttackEnd)
			return mAttackDur <= 0 ? 1 : convexAt((t - mDelayEnd) / mAttackDur);
		if (t < mHoldEnd)
			return 1;
		if (t < mDecayEnd)
			return mDecayDur <= 0 ? mSustain : 1 + (mSustain - 1) * ((t - mHoldEnd) / mDecayDur);
		return mSustain;
	}

	/** 按当前调制包络电平刷新播放步长和滤波器截止（每 64 采样调用一次） */
	function applyModulation(t:Int):Void
	{
		if (modToFc == 0 && modToPitch == 0)
			return;
		var mv = modEnvValue(t);
		if (modToPitch != 0)
			modStepMul = Math.pow(2, modToPitch * mv / 1200);
		if (modToFc != 0 && filterOn)
			updateFilterCutoff(baseFilterCents + modToFc * mv, outRate);
	}

	/** 只换系数，保留滤波器状态（截止频率连续变化时不能清零，否则每 64 采样一个咔哒） */
	function updateFilterCutoff(cutoffCents:Float, sampleRate:Int):Void
	{
		if (cutoffCents < 1500)
			cutoffCents = 1500;
		else if (cutoffCents > 13500)
			cutoffCents = 13500;

		var hz = absCentsToHz(cutoffCents);
		var maxHz = sampleRate * 0.45;
		if (hz > maxHz)
			hz = maxHz;
		var resonanceGain = Math.pow(10, (filterQ - 30.1) / 200);
		var w = 2 * Math.PI * hz / sampleRate;
		var cosw = Math.cos(w);
		var alpha = Math.sin(w) / (2 * resonanceGain);
		var b1 = 1 - cosw;
		var b0 = b1 / 2;
		var na0 = 1 + alpha;
		fa0 = b0 / na0;
		fa1 = b1 / na0;
		fa2 = b0 / na0;
		fa3 = (-2 * cosw) / na0;
		fa4 = (1 - alpha) / na0;
	}

	/** RBJ 双二阶低通，系数与 spessasynth 完全一致（Q 由 cB 谐振反推，0 = 巴特沃斯） */
	function setupFilter(cutoffCents:Float, qCb:Float, sampleRate:Int):Void
	{
		filterQ = qCb;
		updateFilterCutoff(cutoffCents, sampleRate);
		fx1 = 0;
		fx2 = 0;
		fy1 = 0;
		fy2 = 0;
		filterOn = true;
	}

	public inline function isReleased():Bool
	{
		return releaseStart >= 0;
	}

	/** 开始释放阶段：从当前包络等级线性斜坡降到静音 */
	public function beginRelease():Void
	{
		if (inRelease)
			return;
		inRelease = true;
		relTime = 0;

		var cb:Float;
		if (envTime < delayEnd)
			cb = CB_SILENCE;
		else if (envTime < attackEnd)
		{
			// 攻击段是线性增益，换算成 dB 后继续按 dB 线性下降，听感才是平滑的
			var elapsed = 1 - (attackEnd - envTime) / attackDur;
			cb = elapsed <= 0 ? CB_SILENCE : -200 * Math.log(elapsed) / LN10;
		}
		else if (envTime < holdEnd)
			cb = 0;
		else if (envTime < decayEnd)
			cb = (1 - (decayEnd - envTime) / decayDur) * sustainCb;
		else
			cb = sustainCb;

		if (cb < 0)
			cb = 0;
		else if (cb > CB_SILENCE)
			cb = CB_SILENCE;
		relCb = cb;
		relDurCb = CB_SILENCE - cb;

		var total = fastRelease ? rawTimecentsToSamples(-2320, outRate) : releaseSamples;
		var duration = total * (relDurCb / CB_SILENCE);
		relDur = duration < 1 ? 1 : duration;

		// mode 3：只循环到释放，之后直通到采样末尾
		if (mode == 3)
			looping = false;

		// 调制包络同步进入释放：从当前电平线性降到 0
		if (!mInRelease)
		{
			mRelStart = modEnvValue(envTime);
			mInRelease = true;
			mRelDur = mRelStart <= 0 ? 0 : mReleaseSamples * mRelStart;
		}

		if (cb >= PERCEIVED_CB_SILENCE)
			active = false;
	}

	/**
	 *  把本声部按左右声道叠加进混音缓冲。
	 *  @param outL / outR 左右声道输出缓冲，[0, count) 对应绝对采样点 [blockStart, blockStart+count)
	 *  @param blockStart 本块起点的绝对采样点
	 *  @return 声部是否还需要继续渲染
	 */
	public function render(outL:Array<Float>, outR:Array<Float>, blockStart:Int, count:Int):Bool
	{
		if (!active)
			return false;

		var i = 0;
		if (start > blockStart)
		{
			i = start - blockStart;
			if (i >= count)
				return true;
		}

		var d = data;
		var n = d.length;
		var cur = cursor;
		var st = step * tuneRatio * modStepMul;
		var e = endPos;
		var le = loopEndPos;
		var ll = loopLen;
		var lp = looping;
		var alt = altLoop;
		var turnPoint = turn;
		var gain = ampGain * chanGain;
		var gl = gain * panL;
		var gr = gain * panR;
		var envt = envTime;
		var t0 = blockStart;
		var relPending = releaseStart >= 0 && !inRelease;
		var rs = releaseStart;
		var m = mode;
		var voiceStart = start;
		var modulate = modToFc != 0 || modToPitch != 0;

		// 滤波状态与系数提到局部变量：这是每采样都要用的热数据，
		// 留在 this 上每次都要走一次内存读写，几千声部时差别很明显
		var fo = filterOn;
		var c0 = fa0, c1 = fa1, c2 = fa2, c3 = fa3, c4 = fa4;
		var x1 = fx1, x2 = fx2, y1 = fy1, y2 = fy2;
		// 包络进入稳态（decay 走完、未释放）后电平恒定，不必每采样判断阶段
		var steady = !inRelease && envt >= decayEnd;
		var susGain = sustainGain;
		// 包络各阶段边界也提到局部变量：每采样都从 this 上读一次是纯浪费
		var dlyEnd = delayEnd;
		var aEnd = attackEnd;
		var aDur = attackDur;
		var hEnd = holdEnd;
		var dEnd = decayEnd;
		var dDur = decayDur;
		var sCb = sustainCb;

		// cpp 上直接拿裸指针写混音缓冲：Array<Float> 每个采样要做一次边界检查
		// 和两次智能指针引用计数增减，几万声部时这部分开销很可观。
		// 缓冲在渲染期间不会被重新分配，指针始终有效。
		#if cpp
		var pL = cpp.NativeArray.address(outL, 0);
		var pR = cpp.NativeArray.address(outR, 0);
		#end

		while (i < count)
		{
			// 调制量每 64 采样更新一次：滤波器重算要 sin/cos，音高要 pow，
			// 逐采样做太贵；64 采样约 1.5ms，听不出台阶。
			if (modulate && ((t0 + i - voiceStart) & 63) == 0)
			{
				applyModulation(t0 + i - voiceStart);
				st = step * tuneRatio * modStepMul;
				// 调制可能改了截止频率，系数要重新读进局部变量
				c0 = fa0; c1 = fa1; c2 = fa2; c3 = fa3; c4 = fa4;
			}

			if (relPending && t0 + i >= rs)
			{
				beginRelease();
				relPending = false;
				steady = false;
				lp = looping;
				if (!active)
					break;
			}

			// ---- 音量包络 ----
			envt++;
			var env:Float;
			if (steady)
				env = susGain;
			else if (inRelease)
			{
				relTime++;
				var cb = relCb + relDurCb * (relTime / relDur);
				if (cb >= PERCEIVED_CB_SILENCE)
				{
					active = false;
					break;
				}
				env = cbToGain(cb);
			}
			else if (envt < dlyEnd)
				env = 0;
			else if (envt < aEnd)
				env = (envt - dlyEnd) / aDur;
			else if (envt < hEnd)
				env = 1;
			else if (envt < dEnd)
				env = cbToGain((1 - (dEnd - envt) / dDur) * sCb);
			else
				env = susGain;

			// ---- 采样取值 ----
			if (m == 2 && !inRelease)
			{
				// 释放后才开始发声（Polyphone 的私有扩展），释放前只推进包络
				i++;
				continue;
			}

			var value:Float;
			if (lp)
			{
				while (cur >= le)
					cur -= ll;
				var ci = Std.int(cur);
				var idx = ci;
				var nxt = ci + 1;
				if (nxt >= le)
					nxt -= ll;
				if (alt)
				{
					if (idx > turnPoint)
						idx = Std.int(2 * turnPoint - idx);
					if (nxt > turnPoint)
						nxt = Std.int(2 * turnPoint - nxt);
				}
				if (idx < 0)
					idx = 0;
				else if (idx >= n)
					idx = n - 1;
				if (nxt < 0)
					nxt = 0;
				else if (nxt >= n)
					nxt = n - 1;
				var frac = cur - ci;
				var a0 = d[idx];
				var a1 = d[nxt];
				value = a0 + (a1 - a0) * frac;
			}
			else
			{
				var idx = Std.int(cur);
				if (idx + 1 >= e || idx + 1 >= n)
				{
					// 到达采样末端
					active = false;
					break;
				}
				if (idx < 0)
					idx = 0;
				var frac = cur - idx;
				var b0 = d[idx];
				var b1 = d[idx + 1];
				value = b0 + (b1 - b0) * frac;
			}

			// ---- 低通 + 增益 ----
			if (fo)
			{
				var y = c0 * value + c1 * x1 + c2 * x2 - c4 * y2 - c3 * y1;
				x2 = x1;
				x1 = value;
				y2 = y1;
				y1 = y;
				value = y;
			}

			var sample = value * env;
			#if cpp
			pL[i] += sample * gl;
			pR[i] += sample * gr;
			#else
			outL[i] += sample * gl;
			outR[i] += sample * gr;
			#end
			cur += st;
			i++;
		}

		fx1 = x1;
		fx2 = x2;
		fy1 = y1;
		fy2 = y2;
		cursor = cur;
		envTime = envt;
		return active;
	}
}

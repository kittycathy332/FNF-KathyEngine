package backend.soundfont;

/**
 *  SoundFont2 生成器（generator）编号与取值限制。
 *
 *  ----------------------------------------------------------------
 *  本文件是 spessasynth_core 4.4.12 的 Haxe 改写版。
 *  上游：https://github.com/spessasus/spessasynth_core
 *  上游版权归原作者 spessasus 所有，以 Apache License 2.0 授权；
 *  本文件同样以 Apache License 2.0 提供。
 *  对应的上游源文件：src/soundbank/basic_soundbank/generator_types.ts
 *  ----------------------------------------------------------------
 *
 *  生成器的值存放在定长 Int 数组里（下标即生成器编号），未设置用 NONE 标记，
 *  这样区域合并时不需要哈希查找，热路径只有数组读写。
 */
class Gen
{
	// ---- 采样控制 ----
	public static inline var START_ADDRS_OFFSET = 0;
	public static inline var END_ADDRS_OFFSET = 1;
	public static inline var STARTLOOP_ADDRS_OFFSET = 2;
	public static inline var ENDLOOP_ADDRS_OFFSET = 3;
	public static inline var START_ADDRS_COARSE_OFFSET = 4;
	public static inline var END_ADDRS_COARSE_OFFSET = 12;
	public static inline var STARTLOOP_ADDRS_COARSE_OFFSET = 45;
	public static inline var ENDLOOP_ADDRS_COARSE_OFFSET = 50;

	// ---- 音高调制 ----
	public static inline var MOD_LFO_TO_PITCH = 5;
	public static inline var VIB_LFO_TO_PITCH = 6;
	public static inline var MOD_ENV_TO_PITCH = 7;

	// ---- 低通滤波 ----
	public static inline var INITIAL_FILTER_FC = 8;
	public static inline var INITIAL_FILTER_Q = 9;
	public static inline var MOD_LFO_TO_FILTER_FC = 10;
	public static inline var MOD_ENV_TO_FILTER_FC = 11;

	// ---- 音量 / 声像 / 效果发送 ----
	public static inline var MOD_LFO_TO_VOLUME = 13;
	public static inline var CHORUS_EFFECTS_SEND = 15;
	public static inline var REVERB_EFFECTS_SEND = 16;
	public static inline var PAN = 17;
	public static inline var INITIAL_ATTENUATION = 48;

	// ---- LFO ----
	public static inline var DELAY_MOD_LFO = 21;
	public static inline var FREQ_MOD_LFO = 22;
	public static inline var DELAY_VIB_LFO = 23;
	public static inline var FREQ_VIB_LFO = 24;

	// ---- 调制包络 ----
	public static inline var DELAY_MOD_ENV = 25;
	public static inline var ATTACK_MOD_ENV = 26;
	public static inline var HOLD_MOD_ENV = 27;
	public static inline var DECAY_MOD_ENV = 28;
	public static inline var SUSTAIN_MOD_ENV = 29;
	public static inline var RELEASE_MOD_ENV = 30;
	public static inline var KEYNUM_TO_MOD_ENV_HOLD = 31;
	public static inline var KEYNUM_TO_MOD_ENV_DECAY = 32;

	// ---- 音量包络 ----
	public static inline var DELAY_VOL_ENV = 33;
	public static inline var ATTACK_VOL_ENV = 34;
	public static inline var HOLD_VOL_ENV = 35;
	public static inline var DECAY_VOL_ENV = 36;
	public static inline var SUSTAIN_VOL_ENV = 37;
	public static inline var RELEASE_VOL_ENV = 38;
	public static inline var KEYNUM_TO_VOL_ENV_HOLD = 39;
	public static inline var KEYNUM_TO_VOL_ENV_DECAY = 40;

	// ---- 区域索引与范围 ----
	public static inline var INSTRUMENT = 41;
	public static inline var KEY_RANGE = 43;
	public static inline var VEL_RANGE = 44;
	public static inline var KEYNUM = 46;
	public static inline var VELOCITY = 47;
	public static inline var SAMPLE_ID = 53;
	public static inline var SAMPLE_MODES = 54;

	// ---- 其它 ----
	public static inline var COARSE_TUNE = 51;
	public static inline var FINE_TUNE = 52;
	public static inline var SCALE_TUNING = 56;
	public static inline var EXCLUSIVE_CLASS = 57;
	public static inline var OVERRIDING_ROOT_KEY = 58;
	public static inline var END_OPER = 60;

	/** 生成器编号上限（含 endOper），定长数组长度 = MAX + 1 */
	public static inline var MAX = END_OPER;

	/** 未设置哨兵。合法取值远大于 -1e9，不会冲突 */
	public static inline var NONE = -1000000000;

	/**
	 *  只允许出现在 instrument 级的生成器（SF2 2.04 第 8.1.2 节）。
	 *  preset 级出现时必须整条忽略，而不是覆盖或相加——覆盖会改写采样偏移，
	 *  相加则会让 sampleModes / 根键这类枚举值变成垃圾。
	 */
	public static var INSTRUMENT_ONLY(get, never):Array<Bool>;

	static var instrumentOnly:Array<Bool>;

	static function get_INSTRUMENT_ONLY():Array<Bool>
	{
		if (instrumentOnly != null)
			return instrumentOnly;
		var list = [
			START_ADDRS_OFFSET, END_ADDRS_OFFSET, STARTLOOP_ADDRS_OFFSET, ENDLOOP_ADDRS_OFFSET, START_ADDRS_COARSE_OFFSET,
			END_ADDRS_COARSE_OFFSET, STARTLOOP_ADDRS_COARSE_OFFSET, ENDLOOP_ADDRS_COARSE_OFFSET, KEYNUM, VELOCITY, SAMPLE_MODES,
			EXCLUSIVE_CLASS, OVERRIDING_ROOT_KEY
		];
		var flags = [];
		for (i in 0...MAX + 1)
			flags.push(false);
		for (t in list)
			flags[t] = true;
		instrumentOnly = flags;
		return instrumentOnly;
	}

	static var limitMin:Array<Int>;
	static var limitMax:Array<Int>;
	static var limitDef:Array<Int>;

	/** 惰性构造限制表：解析每个音色库都会用到，但只建一次 */
	public static function ensureLimits():Void
	{
		if (limitMin != null)
			return;
		limitMin = [];
		limitMax = [];
		limitDef = [];
		for (i in 0...MAX + 1)
		{
			limitMin.push(-32768);
			limitMax.push(32767);
			limitDef.push(0);
		}

		define(INITIAL_FILTER_FC, 1500, 13500, 13500);
		define(INITIAL_FILTER_Q, 0, 960, 0);
		define(MOD_LFO_TO_PITCH, -12000, 12000, 0);
		define(VIB_LFO_TO_PITCH, -12000, 12000, 0);
		define(MOD_ENV_TO_PITCH, -12000, 12000, 0);
		define(MOD_LFO_TO_FILTER_FC, -12000, 12000, 0);
		define(MOD_ENV_TO_FILTER_FC, -12000, 12000, 0);
		define(MOD_LFO_TO_VOLUME, -960, 960, 0);
		define(CHORUS_EFFECTS_SEND, 0, 1000, 0);
		define(REVERB_EFFECTS_SEND, 0, 1000, 0);
		define(PAN, -500, 500, 0);

		define(DELAY_MOD_LFO, -32768, 5000, -12000);
		define(FREQ_MOD_LFO, -16000, 4500, 0);
		define(DELAY_VIB_LFO, -32768, 5000, -12000);
		define(FREQ_VIB_LFO, -16000, 4500, 0);

		define(DELAY_MOD_ENV, -32768, 5000, -12000);
		define(ATTACK_MOD_ENV, -32768, 8000, -12000);
		define(HOLD_MOD_ENV, -32768, 5000, -12000);
		define(DECAY_MOD_ENV, -12000, 8000, -12000);
		define(SUSTAIN_MOD_ENV, 0, 1000, 0);
		define(RELEASE_MOD_ENV, -12000, 8000, -12000);
		define(KEYNUM_TO_MOD_ENV_HOLD, -1200, 1200, 0);
		define(KEYNUM_TO_MOD_ENV_DECAY, -1200, 1200, 0);

		define(DELAY_VOL_ENV, -32768, 5000, -12000);
		define(ATTACK_VOL_ENV, -32768, 8000, -12000);
		define(HOLD_VOL_ENV, -32768, 5000, -12000);
		define(DECAY_VOL_ENV, -12000, 8000, -12000);
		define(SUSTAIN_VOL_ENV, 0, 1440, 0);
		define(RELEASE_VOL_ENV, -12000, 8000, -12000);
		define(KEYNUM_TO_VOL_ENV_HOLD, -1200, 1200, 0);
		define(KEYNUM_TO_VOL_ENV_DECAY, -1200, 1200, 0);

		define(KEYNUM, -1, 127, -1);
		define(VELOCITY, -1, 127, -1);
		define(INITIAL_ATTENUATION, 0, 1440, 0);
		define(COARSE_TUNE, -120, 120, 0);
		define(FINE_TUNE, -12700, 12700, 0);
		define(SCALE_TUNING, 0, 1200, 100);
		define(EXCLUSIVE_CLASS, 0, 32767, 0);
		define(OVERRIDING_ROOT_KEY, -1, 127, -1);
		define(SAMPLE_MODES, 0, 4, 0);
	}

	static inline function define(type:Int, min:Int, max:Int, def:Int):Void
	{
		limitMin[type] = min;
		limitMax[type] = max;
		limitDef[type] = def;
	}

	public static inline function minOf(type:Int):Int
	{
		return limitMin[type];
	}

	public static inline function maxOf(type:Int):Int
	{
		return limitMax[type];
	}

	public static inline function defaultOf(type:Int):Int
	{
		return limitDef[type];
	}

	/** 按 SF2 限制裁剪；文件里存在越界值时用 */
	public static inline function clamp(type:Int, value:Int):Int
	{
		if (type < 0 || type > MAX)
			return value;
		var lo = limitMin[type];
		var hi = limitMax[type];
		if (value < lo)
			return lo;
		if (value > hi)
			return hi;
		return value;
	}

	/** 取值，未设置时返回该生成器的默认值 */
	public static inline function orDefault(gens:Array<Int>, type:Int):Int
	{
		var v = gens[type];
		return v == NONE ? limitDef[type] : v;
	}
}

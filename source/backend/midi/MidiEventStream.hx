package backend.midi;

/**
 * 播放专用的紧凑事件流（SoA：Structure of Arrays）。
 *
 * 为什么不用 Array<MidiEvent>：
 *   大型黑乐谱（4.3K，879 万事件 / 433 万音符）用匿名对象数组时，
 *   每个 MidiEvent + MidiMessage 对象约 48~96 字节 → 400~800MB；
 *   播放器再复制成 scheduled 数组 → 峰值超 1GB，hxcpp GC 直接耗尽。
 *
 *   这里用两个并行 Int 数组，每个事件仅 8 字节 → 879 万事件约 70MB。
 *   Int 在 hxcpp 下是原生 32 位整数（非对象），数组紧凑且缓存友好。
 *
 * 消息打包格式（32 位）：
 *   bits 28-31: type（数值即优先级，见常量定义，保证同 tick 排序正确）
 *   bits 24-27: channel (0-15)
 *   bits 16-23: data1（note / controller / program / tempo byte0）
 *   bits  8-15: data2（velocity / value / tempo byte1 / bend low7）
 *   bits  0- 7: data3（tempo byte2 / bend high7 备用）
 */
class MidiEventStream
{
	// 类型数值本身就是同 tick 内的优先级：tempo 先于音符，noteOff 先于 noteOn
	public static inline var TEMPO:Int = 0;
	public static inline var TIME_SIG:Int = 1;
	public static inline var PROGRAM:Int = 2;
	public static inline var CONTROL:Int = 3;
	public static inline var BEND:Int = 4;
	public static inline var NOTE_OFF:Int = 5;
	public static inline var NOTE_ON:Int = 6;
	public static inline var END_OF_TRACK:Int = 7;

	/** 每个事件在曲目中的采样位置（按升序） */
	public var samples:Array<Int>;
	/** 打包的消息 */
	public var packed:Array<Int>;
	public var count:Int = 0;

	public var division:Int = 480;
	public var durationSamples:Int = 0;
	public var totalNotes:Int = 0;
	/** 文件头里的 SMF format 与轨道数（UI 显示用） */
	public var format:Int = 0;
	public var tracks:Int = 0;

	/** tempo map：变化点的采样位置 / beat / 微秒每拍 */
	public var tempoSamples:Array<Int>;
	public var tempoBeats:Array<Float>;
	public var tempoMicros:Array<Int>;

	public function new()
	{
		samples = [];
		packed = [];
		tempoSamples = [];
		tempoBeats = [];
		tempoMicros = [];
	}

	public inline function add(sample:Int, type:Int, ch:Int, d1:Int, d2:Int, d3:Int):Void
	{
		samples.push(sample);
		packed.push((type << 28) | (ch << 24) | (d1 << 16) | (d2 << 8) | d3);
		count++;
	}

	public inline static function type(p:Int):Int { return p >>> 28; }
	public inline static function channel(p:Int):Int { return (p >>> 24) & 0xF; }
	public inline static function data1(p:Int):Int { return (p >>> 16) & 0xFF; }
	public inline static function data2(p:Int):Int { return (p >>> 8) & 0xFF; }
	public inline static function data3(p:Int):Int { return p & 0xFF; }

	/** tempo 的 24 位微秒数 */
	public inline static function tempoOf(p:Int):Int
	{
		return (data1(p) << 16) | (data2(p) << 8) | data3(p);
	}

	/** pitch bend 的 14 位有符号值（data1=低7位, data2=高7位） */
	public inline static function bendOf(p:Int):Int
	{
		return ((data1(p) << 7) | data2(p)) - 8192;
	}

	/**
	 * 按当前采样位置查 tempo 区间，返回区间起点索引。
	 * tempo 点数很少（本例 1847），线性查找足够。
	 */
	public function tempoIndexAt(sample:Int):Int
	{
		var idx = 0;
		for (i in 0...tempoSamples.length)
		{
			if (tempoSamples[i] <= sample)
				idx = i;
			else
				break;
		}
		return idx;
	}
}

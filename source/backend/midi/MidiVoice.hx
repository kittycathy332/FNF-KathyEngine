package backend.midi;

/**
 * 声部数据结构。
 *
 * 必须保持为 class 而非 anonymous typedef：hxcpp 下匿名结构的字段访问是
 * 动态查找（__Field），实测比 class 的静态字段访问慢约 19 倍。
 * voiceSample 每个采样每声部都要访问多个字段，这是整个合成器的最热路径。
 */
class MidiVoice
{
	public var active:Bool;
	public var channel:Int;
	public var note:Int;
	public var program:Int;
	public var freq:Float;
	public var baseFreq:Float;
	public var velocity:Float;
	public var volume:Float;
	public var start:Int;
	public var releaseStart:Int;
	public var phase:Float;
	public var drum:Bool;

	public function new(channel:Int, note:Int, program:Int, freq:Float, velocity:Float,
		volume:Float, start:Int, drum:Bool)
	{
		this.active = true;
		this.channel = channel;
		this.note = note;
		this.program = program;
		this.freq = freq;
		this.baseFreq = freq;
		this.velocity = velocity;
		this.volume = volume;
		this.start = start;
		this.releaseStart = -1;
		this.phase = 0.0;
		this.drum = drum;
	}
}

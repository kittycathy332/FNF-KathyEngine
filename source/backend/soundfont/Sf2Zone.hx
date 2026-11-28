package backend.soundfont;

/**
 *  SoundFont2 区域（zone）。
 *
 *  ----------------------------------------------------------------
 *  本文件是 spessasynth_core 4.4.12 的 Haxe 改写版。
 *  上游：https://github.com/spessasus/spessasynth_core
 *  上游版权归原作者 spessasus 所有，以 Apache License 2.0 授权；
 *  本文件同样以 Apache License 2.0 提供。
 *  对应的上游源文件：src/soundbank/basic_soundbank/basic_zone.ts
 *  + basic_instrument_zone.ts + basic_preset_zone.ts
 *  ----------------------------------------------------------------
 *  preset 区域指向一个 instrument，instrument 区域指向一个 sample。
 *  生成器值用定长数组存储：下标就是生成器编号，未设置是 Gen.NONE。
 *  全局区域（没有索引生成器的第一个区域）由 Sf2Instrument / Sf2Preset 单独持有，
 *  不放在 zones 列表里。
 */
class Sf2Zone
{
	public var keyLo:Int = 0;
	public var keyHi:Int = 127;
	public var velLo:Int = 0;
	public var velHi:Int = 127;

	/** 区域自己声明了键位 / 力度范围；没声明时要用全局区域的范围（SF2 的区域继承规则） */
	public var hasKeyRange:Bool = false;
	public var hasVelRange:Bool = false;

	/** 长度 Gen.MAX + 1，未设置项为 Gen.NONE */
	public var gens:Array<Int>;

	/** instrument 区域使用 */
	public var sample:Sf2Sample;

	/** preset 区域使用 */
	public var instrument:Sf2Instrument;

	public function new()
	{
		gens = [];
		for (i in 0...Gen.MAX + 1)
			gens.push(Gen.NONE);
	}

	public inline function get(type:Int):Int
	{
		return gens[type];
	}

	/** 写入生成器；范围类生成器同时更新 keyLo/keyHi 等字段 */
	public function set(type:Int, value:Int):Void
	{
		if (type < 0 || type > Gen.MAX)
			return;
		switch (type)
		{
			case Gen.KEY_RANGE:
				keyLo = value & 0x7F;
				keyHi = (value >> 8) & 0x7F;
				hasKeyRange = true;
			case Gen.VEL_RANGE:
				velLo = value & 0x7F;
				velHi = (value >> 8) & 0x7F;
				hasVelRange = true;
			default:
				gens[type] = value;
		}
	}

	/** 该生成器是否在当前区域里被显式设置过 */
	public inline function has(type:Int):Bool
	{
		return gens[type] != Gen.NONE;
	}

	public inline function matches(key:Int, velocity:Int):Bool
	{
		return key >= keyLo && key <= keyHi && velocity >= velLo && velocity <= velHi;
	}
}

package backend.soundfont;

/**
 *  SoundFont2 乐器（instrument）。
 *  一个乐器由若干区域组成，每个区域引用一个采样。
 *
 *  ----------------------------------------------------------------
 *  本文件是 spessasynth_core 4.4.12 的 Haxe 改写版。
 *  上游：https://github.com/spessasus/spessasynth_core
 *  上游版权归原作者 spessasus 所有，以 Apache License 2.0 授权；
 *  本文件同样以 Apache License 2.0 提供。
 *  对应的上游源文件：src/soundbank/basic_soundbank/basic_instrument.ts
 *  ----------------------------------------------------------------
 */
class Sf2Instrument
{
	public var name:String = "";
	public var zones:Array<Sf2Zone> = [];

	/** inst 里给定的区域数量（由相邻 zoneStartIndex 相减得到） */
	public var zonesCount:Int = 0;

	/** 全局区域的生成器，作为本乐器所有区域的默认值（可为 null） */
	public var globalGens:Array<Int>;

	/** 全局区域声明的键位 / 力度范围（区域自己没声明时生效） */
	public var globalKeyLo:Int = 0;
	public var globalKeyHi:Int = 127;
	public var globalVelLo:Int = 0;
	public var globalVelHi:Int = 127;
	public var hasGlobalKeyRange:Bool = false;
	public var hasGlobalVelRange:Bool = false;

	/** 被多少个 preset 区域引用；用于统计与裁剪 */
	public var useCount:Int = 0;

	public function new(name:String)
	{
		this.name = name;
	}
}

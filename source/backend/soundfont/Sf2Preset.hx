package backend.soundfont;

/**
 *  SoundFont2 预设（preset）。
 *  bankMSB / bankLSB / program 三者共同定位一个音色；
 *  wBank 的最高位是 GM/GS 鼓组标记（bank 128）。
 *
 *  ----------------------------------------------------------------
 *  本文件是 spessasynth_core 4.4.12 的 Haxe 改写版。
 *  上游：https://github.com/spessasus/spessasynth_core
 *  上游版权归原作者 spessasus 所有，以 Apache License 2.0 授权；
 *  本文件同样以 Apache License 2.0 提供。
 *  对应的上游源文件：src/soundbank/basic_soundbank/basic_preset.ts
 *  ----------------------------------------------------------------
 */
class Sf2Preset
{
	public var name:String = "";
	public var program:Int = 0;
	public var bankMSB:Int = 0;
	public var bankLSB:Int = 0;
	/** wBank & 0x80：传统 GM/GS 鼓组 */
	public var isGMGSDrum:Bool = false;

	public var zones:Array<Sf2Zone> = [];

	/** phdr 里给定的区域数量（由相邻 zoneStartIndex 相减得到） */
	public var zonesCount:Int = 0;

	/** 全局区域的生成器，作为本 preset 所有区域的默认值（可为 null） */
	public var globalGens:Array<Int>;

	/** 全局区域声明的键位 / 力度范围（区域自己没声明时生效） */
	public var globalKeyLo:Int = 0;
	public var globalKeyHi:Int = 127;
	public var globalVelLo:Int = 0;
	public var globalVelHi:Int = 127;
	public var hasGlobalKeyRange:Bool = false;
	public var hasGlobalVelRange:Bool = false;

	public function new(name:String)
	{
		this.name = name;
	}

	/** 实际使用的 bank 号：鼓组统一算作 128 */
	public inline function bank():Int
	{
		if (isGMGSDrum)
			return 128;
		return (bankMSB << 7) | bankLSB;
	}
}

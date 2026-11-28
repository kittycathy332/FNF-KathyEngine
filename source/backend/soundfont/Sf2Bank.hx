package backend.soundfont;

/**
 *  解析后可用于播放的音色库。
 *
 *  ----------------------------------------------------------------
 *  本文件是 spessasynth_core 4.4.12 的 Haxe 改写版。
 *  上游：https://github.com/spessasus/spessasynth_core
 *  上游版权归原作者 spessasus 所有，以 Apache License 2.0 授权；
 *  本文件同样以 Apache License 2.0 提供。
 *  对应的上游源文件：src/soundbank/basic_soundbank/basic_soundbank.ts
 *  + basic_zone.ts + soundfont/read/presets.ts + instrument_zones.ts
 *  ----------------------------------------------------------------
 *
 *  只保留播放需要的信息；写入 / 裁剪 / 转换等工具能力在后续阶段加。
 *  zone 合并遵循 SF2 2.04：
 *    preset 级生成器 + instrument 级生成器，
 *    少数只允许出现在 instrument 级的生成器由 preset 级覆盖。
 */
typedef Sf2VoiceZone =
{
	/** 最终使用的采样 */
	var sample:Sf2Sample;
	/** 合并后的生成器表，长度 Gen.MAX + 1，未设置项为 Gen.NONE */
	var gens:Array<Int>;
	var keyLo:Int;
	var keyHi:Int;
	var velLo:Int;
	var velHi:Int;
}

/** SoundFont 的 INFO 元数据 */
typedef Sf2Info =
{
	name:String,
	software:String,
	engineer:String,
	product:String,
	copyright:String,
	comment:String,
	versionMajor:Int,
	versionMinor:Int
}

class Sf2Bank
{
	public var info:Sf2Info;
	public var presets:Array<Sf2Preset> = [];
	public var instruments:Array<Sf2Instrument> = [];
	public var samples:Array<Sf2Sample> = [];

	/** bank<<7|program -> preset */
	var presetIndex:Map<Int, Sf2Preset>;

	public function new()
	{
		info = {
			name: "",
			software: "",
			engineer: "",
			product: "",
			copyright: "",
			comment: "",
			versionMajor: 2,
			versionMinor: 0
		};
	}

	/** 建立 (bank, program) 查找表，解析完成后调用一次 */
	public function buildIndex():Void
	{
		presetIndex = new Map();
		for (p in presets)
		{
			var key = (p.bank() << 7) | p.program;
			// 同 bank 同 program 时保留第一个（与主流播放器一致）
			if (!presetIndex.exists(key))
				presetIndex.set(key, p);
		}
	}

	/**
	 *  按 bank / program 取预设。
	 *  找不到时按 SF2 惯例回退到 bank 0（鼓组回退到鼓组 bank），
	 *  再找不到就返回 null，由调用方决定降级策略。
	 */
	public function getPreset(bank:Int, program:Int):Sf2Preset
	{
		if (presetIndex == null)
			buildIndex();
		var p = presetIndex.get((bank << 7) | program);
		if (p != null)
			return p;
		if (bank != 0)
		{
			p = presetIndex.get(program);
			if (p != null)
				return p;
		}
		return null;
	}

	/**
	 *  取某个音高 / 力度下所有命中的发声区域。
	 *  返回的每个元素都是一个独立的声部来源（多区域叠加是 SF2 的正常表现，
	 *  真实音色库里区域重叠很常见：同一采样会在相邻键位区间各放一份）。
	 */
	public function getZones(preset:Sf2Preset, key:Int, velocity:Int):Array<Sf2VoiceZone>
	{
		var out:Array<Sf2VoiceZone> = [];
		if (preset == null)
			return out;

		for (pz in preset.zones)
		{
			if (!rangeMatches(pz, preset.globalKeyLo, preset.globalKeyHi, preset.globalVelLo, preset.globalVelHi,
				preset.hasGlobalKeyRange, preset.hasGlobalVelRange, key, velocity))
				continue;
			var inst = pz.instrument;
			if (inst == null)
				continue;

			for (iz in inst.zones)
			{
				if (!rangeMatches(iz, inst.globalKeyLo, inst.globalKeyHi, inst.globalVelLo, inst.globalVelHi,
					inst.hasGlobalKeyRange, inst.hasGlobalVelRange, key, velocity))
					continue;

				var gens = mergeGens(iz.gens, inst.globalGens, pz.gens, preset.globalGens);
				out.push({
					sample: iz.sample,
					gens: gens,
					keyLo: iz.keyLo,
					keyHi: iz.keyHi,
					velLo: iz.velLo,
					velHi: iz.velHi
				});
			}
		}
		return out;
	}

	/** 区域自己声明了范围就用自己的，否则继承全局区域，再否则全范围 */
	static function rangeMatches(zone:Sf2Zone, gKeyLo:Int, gKeyHi:Int, gVelLo:Int, gVelHi:Int, hasGKey:Bool, hasGVel:Bool,
			key:Int, velocity:Int):Bool
	{
		var kLo = zone.keyLo;
		var kHi = zone.keyHi;
		if (!zone.hasKeyRange && hasGKey)
		{
			kLo = gKeyLo;
			kHi = gKeyHi;
		}
		var vLo = zone.velLo;
		var vHi = zone.velHi;
		if (!zone.hasVelRange && hasGVel)
		{
			vLo = gVelLo;
			vHi = gVelHi;
		}
		return key >= kLo && key <= kHi && velocity >= vLo && velocity <= vHi;
	}

	/**
	 *  合并四层生成器。顺序与 spessasynth（BasicPreset.getVoiceParameters）一致：
	 *    1. 以每个生成器的**默认值**为底（这一步很关键：preset 级是偏移量，
	 *       必须叠加在默认值上，而不是叠加在 0 上，否则 initialFilterFc 这类
	 *       量程很窄的参数会被裁到边界，音色直接哑掉）
	 *    2. instrument 全局区域覆盖，instrument 局部区域再覆盖
	 *    3. preset 全局区域相加，preset 局部区域再相加
	 *       （只允许出现在 instrument 级的生成器在 preset 级整条忽略）
	 *    4. 按各生成器的量程裁剪
	 *  返回的数组是完整解析后的值，不再有 Gen.NONE 哨兵。
	 */
	static function mergeGens(zoneGens:Array<Int>, instGlobal:Array<Int>, pzGens:Array<Int>, presetGlobal:Array<Int>):Array<Int>
	{
		Gen.ensureLimits();
		var n = Gen.MAX + 1;
		var merged:Array<Int> = [];
		for (i in 0...n)
			merged.push(Gen.defaultOf(i));

		if (instGlobal != null)
			for (i in 0...n)
				if (instGlobal[i] != Gen.NONE)
					merged[i] = instGlobal[i];
		if (zoneGens != null)
			for (i in 0...n)
				if (zoneGens[i] != Gen.NONE)
					merged[i] = zoneGens[i];

		var instrumentOnly = Gen.INSTRUMENT_ONLY;
		if (presetGlobal != null)
			for (i in 0...n)
			{
				var v = presetGlobal[i];
				if (v != Gen.NONE && !instrumentOnly[i])
					merged[i] += v;
			}
		if (pzGens != null)
			for (i in 0...n)
			{
				var v = pzGens[i];
				if (v != Gen.NONE && !instrumentOnly[i])
					merged[i] += v;
			}

		for (i in 0...n)
			merged[i] = Gen.clamp(i, merged[i]);
		return merged;
	}
}

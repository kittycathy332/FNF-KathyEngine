package backend.soundfont;

import haxe.io.Bytes;

/**
 *  SoundFont2 解析器。
 *
 *  ----------------------------------------------------------------
 *  本文件是 spessasynth_core 4.4.12 的 Haxe 改写版。
 *  上游：https://github.com/spessasus/spessasynth_core
 *  上游版权归原作者 spessasus 所有，以 Apache License 2.0 授权；
 *  本文件同样以 Apache License 2.0 提供（见仓库 README 的第三方声明）。
 *  对应的上游源文件：src/soundbank/soundfont/read/*.ts
 *  ----------------------------------------------------------------
 *
 *  RIFF 容器 -> INFO（元数据）/ sdta（采样池）/ pdta（phdr/pbag/pgen/inst/ibag/igen/shdr）。
 *
 *  当前阶段只解析 SF2（s16le PCM），SF3 / SF2Pack / SFe / RIFS 会给出明确错误，
 *  后续阶段再补。
 */
class Sf2Reader
{
	public static function parse(bytes:Bytes):Sf2Bank
	{
		Gen.ensureLimits();

		if (bytes.length < 12)
			throw "SF2: 文件太小，不是合法的 SoundFont";

		var root = Chunk.root(bytes);
		switch (root.id)
		{
			case "RIFF":
			case "RIFS":
				throw "SF2: 暂不支持 64 位 RIFS 容器（SFe 4.0 特性）";
			default:
				throw 'SF2: 不是 RIFF 文件（读到 "${root.id}"）';
		}

		var formType = root.str(4);
		switch (formType.toLowerCase())
		{
			case "sfbk":
			case "sfpk":
				throw "SF2: 暂不支持 SF2Pack（整块 Vorbis 压缩）";
			case "sfen":
				throw "SF2: 暂不支持 SFe 扩展格式";
			default:
				throw 'SF2: 不是 SoundFont 文件（form type "${formType}"）';
		}

		var bank = new Sf2Bank();
		var infoChunk:Chunk = null;
		var sdtaChunk:Chunk = null;
		var pdtaChunk:Chunk = null;

		while (root.remaining() >= 8)
		{
			var chunk = root.child();
			if (chunk.id != "LIST")
				continue;
			var listType = chunk.str(4).toLowerCase();
			switch (listType)
			{
				case "info":
					infoChunk = chunk;
				case "sdta":
					sdtaChunk = chunk;
				case "pdta":
					pdtaChunk = chunk;
				default:
			}
		}

		if (infoChunk != null)
			readInfo(bank, infoChunk);
		if (sdtaChunk == null)
			throw "SF2: 缺少 sdta 数据块";
		if (pdtaChunk == null)
			throw "SF2: 缺少 pdta 数据块";

		// ---- sdta: 采样池 ----
		var smplChunk:Chunk = null;
		while (sdtaChunk.remaining() >= 8)
		{
			var chunk = sdtaChunk.child();
			if (chunk.id == "smpl")
				smplChunk = chunk;
		}
		if (smplChunk == null)
			throw "SF2: 缺少 smpl 采样数据块";

		// ---- pdta: 各子块 ----
		var chunks = new Map<String, Chunk>();
		while (pdtaChunk.remaining() >= 8)
		{
			var chunk = pdtaChunk.child();
			chunks.set(chunk.id, chunk);
		}
		for (id in ["phdr", "pbag", "pgen", "inst", "ibag", "igen", "shdr"])
			if (!chunks.exists(id))
				throw 'SF2: 缺少 $id 数据块';

		bank.samples = readSamples(chunks.get("shdr"), smplChunk.dataStart, bytes);
		bank.instruments = readInstrumentHeaders(chunks.get("inst"));
		bank.presets = readPresetHeaders(chunks.get("phdr"));

		var igenGens = readGeneratorList(chunks.get("igen"));
		var ibag = readBag(chunks.get("ibag"));
		applyInstrumentZones(bank, ibag, igenGens);

		var pgenGens = readGeneratorList(chunks.get("pgen"));
		var pbag = readBag(chunks.get("pbag"));
		applyPresetZones(bank, pbag, pgenGens);

		bank.buildIndex();
		return bank;
	}

	// ---------------------------------------------------------------- INFO

	static function readInfo(bank:Sf2Bank, info:Chunk):Void
	{
		while (info.remaining() >= 8)
		{
			var chunk = info.child();
			var text = chunk.text(chunk.remaining());
			switch (chunk.id)
			{
				case "ifil":
					bank.info.versionMajor = infoBytes(chunk, 0);
					bank.info.versionMinor = infoBytes(chunk, 2);
				case "INAM":
					bank.info.name = text;
				case "ISFT":
					bank.info.software = text;
				case "IENG":
					bank.info.engineer = text;
				case "IPRD":
					bank.info.product = text;
				case "ICOP":
					bank.info.copyright = text;
				case "ICMT":
					bank.info.comment = text;
				default:
			}
		}
	}

	static inline function infoBytes(chunk:Chunk, offset:Int):Int
	{
		var p = chunk.dataStart + offset;
		if (p + 1 >= chunk.dataEnd)
			return 0;
		return chunk.bytes.get(p) | (chunk.bytes.get(p + 1) << 8);
	}

	// --------------------------------------------------------------- 采样

	static function readSamples(shdr:Chunk, smplStart:Int, fileBytes:Bytes):Array<Sf2Sample>
	{
		var samples:Array<Sf2Sample> = [];
		while (shdr.remaining() >= 46)
		{
			var name = shdr.text(20);
			var start = shdr.u32();
			var end = shdr.u32();
			var loopStart = shdr.u32();
			var loopEnd = shdr.u32();
			var sampleRate = shdr.u32();
			var pitch = shdr.u8();
			var correction = shdr.u8();
			if (correction > 127)
				correction -= 256;
			var link = shdr.u16();
			var type = shdr.u16();

			if (pitch > 127)
				pitch = 60;

			// SF3 用 type 的 bit4 标记 Vorbis 压缩
			var compressed = (type & 0x10) != 0;
			type = type & ~0x10;

			// 绝对采样点到相对循环点；压缩样本的循环点本来就是相对的
			var loopStartRel = compressed ? loopStart : loopStart - start;
			var loopEndRel = compressed ? loopEnd : loopEnd - start;

			var sample = new Sf2Sample(name, sampleRate, pitch, correction, link, type, start, end, loopStartRel, loopEndRel, compressed,
				fileBytes, smplStart + start * 2);
			samples.push(sample);
		}
		// 去掉终止记录 EOS
		if (samples.length > 0)
			samples.pop();
		for (s in samples)
			s.name = trimName(s.name);
		return samples;
	}

	// ------------------------------------------------------- preset / inst 头

	static function readInstrumentHeaders(inst:Chunk):Array<Sf2Instrument>
	{
		var list:Array<Sf2Instrument> = [];
		var starts:Array<Int> = [];
		while (inst.remaining() >= 22)
		{
			var name = trimName(inst.text(20));
			starts.push(inst.u16());
			list.push(new Sf2Instrument(name));
		}
		// 去掉终止记录 EOI，但它的 zoneStartIndex 仍然是最后一个乐器的结束位置
		if (list.length > 0)
		{
			var terminal = starts.pop();
			list.pop();
			starts.push(terminal);
		}
		for (i in 0...list.length)
			list[i].zonesCount = starts[i + 1] - starts[i];
		return list;
	}

	static function readPresetHeaders(phdr:Chunk):Array<Sf2Preset>
	{
		var list:Array<Sf2Preset> = [];
		var starts:Array<Int> = [];
		while (phdr.remaining() >= 38)
		{
			var name = trimName(phdr.text(20));
			var program = phdr.u16();
			var wBank = phdr.u16();
			var zoneStart = phdr.u16();
			phdr.u32(); // library
			phdr.u32(); // genre
			phdr.u32(); // morphology

			var preset = new Sf2Preset(name);
			preset.program = program & 0x7F;
			preset.bankMSB = wBank & 0x7F;
			preset.bankLSB = (wBank >> 8) & 0x7F;
			preset.isGMGSDrum = (wBank & 0x80) != 0;
			preset.zonesCount = 0;
			list.push(preset);
			starts.push(zoneStart);
		}
		if (list.length > 0)
		{
			var terminal = starts.pop();
			list.pop();
			starts.push(terminal);
		}
		for (i in 0...list.length)
			list[i].zonesCount = starts[i + 1] - starts[i];
		return list;
	}

	// ------------------------------------------------------------ 生成器 / 袋

	static function readGeneratorList(chunk:Chunk):Array<GenEntry>
	{
		var gens:Array<GenEntry> = [];
		while (chunk.remaining() >= 4)
		{
			var type = chunk.u16();
			var value = chunk.i16();
			gens.push({type: type, value: value});
		}
		// 去掉终止记录
		if (gens.length > 0)
			gens.pop();
		return gens;
	}

	static function readBag(chunk:Chunk):BagIndexes
	{
		var gen:Array<Int> = [];
		var mod:Array<Int> = [];
		while (chunk.remaining() >= 4)
		{
			gen.push(chunk.u16());
			mod.push(chunk.u16());
		}
		return {gen: gen, mod: mod};
	}

	static function applyInstrumentZones(bank:Sf2Bank, bag:BagIndexes, rawGens:Array<GenEntry>):Void
	{
		var genIndex = 0;
		for (inst in bank.instruments)
		{
			var count = inst.zonesCount;
			for (i in 0...count)
			{
				if (genIndex + 1 >= bag.gen.length)
					break;
				var from = bag.gen[genIndex++];
				var to = Std.int(Math.min(bag.gen[genIndex], rawGens.length));

				var zone = new Sf2Zone();
				var sampleIndex = -1;
				for (g in from...to)
				{
					var type = rawGens[g].type;
					if (type > Gen.END_OPER)
						continue; // 未知生成器按规范忽略
					if (type == Gen.SAMPLE_ID)
					{
						// sampleID 只是“这个区域有采样”的标记，它后面的生成器照样有效
						//（不少音色库把 sampleID 写在最前面）
						sampleIndex = rawGens[g].value & 0xFFFF;
						continue;
					}
					var value = rawGens[g].value;
					// 文件里存的是 EMU8000 衰减，换算成真 centibel（×0.4）
					if (type == Gen.INITIAL_ATTENUATION)
						value = Math.round(value * 0.4);
					zone.set(type, value);
				}

				if (sampleIndex >= 0)
				{
					if (sampleIndex < bank.samples.length)
					{
						zone.sample = bank.samples[sampleIndex];
						inst.zones.push(zone);
					}
				}
				else if (i == 0)
				{
					// 只有第一个区域可以是全局区域
					inst.globalGens = zone.gens;
					inst.globalKeyLo = zone.keyLo;
					inst.globalKeyHi = zone.keyHi;
					inst.globalVelLo = zone.velLo;
					inst.globalVelHi = zone.velHi;
					inst.hasGlobalKeyRange = zone.hasKeyRange;
					inst.hasGlobalVelRange = zone.hasVelRange;
				}
			}
		}
	}

	static function applyPresetZones(bank:Sf2Bank, bag:BagIndexes, rawGens:Array<GenEntry>):Void
	{
		var genIndex = 0;
		for (preset in bank.presets)
		{
			var count = preset.zonesCount;
			for (i in 0...count)
			{
				if (genIndex + 1 >= bag.gen.length)
					break;
				var from = bag.gen[genIndex++];
				var to = Std.int(Math.min(bag.gen[genIndex], rawGens.length));

				var zone = new Sf2Zone();
				var instrumentIndex = -1;
				for (g in from...to)
				{
					var type = rawGens[g].type;
					if (type > Gen.END_OPER)
						continue;
					if (type == Gen.INSTRUMENT)
					{
						instrumentIndex = rawGens[g].value & 0xFFFF;
						continue;
					}
					zone.set(type, rawGens[g].value);
				}

				if (instrumentIndex >= 0)
				{
					if (instrumentIndex < bank.instruments.length)
					{
						var inst = bank.instruments[instrumentIndex];
						zone.instrument = inst;
						inst.useCount++;
						preset.zones.push(zone);
					}
				}
				else if (i == 0)
				{
					preset.globalGens = zone.gens;
					preset.globalKeyLo = zone.keyLo;
					preset.globalKeyHi = zone.keyHi;
					preset.globalVelLo = zone.velLo;
					preset.globalVelHi = zone.velHi;
					preset.hasGlobalKeyRange = zone.hasKeyRange;
					preset.hasGlobalVelRange = zone.hasVelRange;
				}
			}
		}
	}

	static inline function trimName(raw:String):String
	{
		var end = raw.length;
		while (end > 0)
		{
			var c = raw.charCodeAt(end - 1);
			if (c == 0 || c == 32)
				end--;
			else
				break;
		}
		return raw.substr(0, end);
	}
}

/** 文件里的生成器三元组 */
typedef GenEntry =
{
	var type:Int;
	var value:Int;
}

typedef BagIndexes =
{
	var gen:Array<Int>;
	var mod:Array<Int>;
}

/**
 *  RIFF 块游标。所有位置都是原文件 Bytes 的绝对下标，不复制数据。
 */
class Chunk
{
	public var id:String;
	public var bytes:Bytes;
	public var dataStart:Int;
	public var dataEnd:Int;
	public var pos:Int;

	public function new(id:String, bytes:Bytes, dataStart:Int, size:Int)
	{
		this.id = id;
		this.bytes = bytes;
		this.dataStart = dataStart;
		this.pos = dataStart;
		var end = dataStart + size;
		if (end > bytes.length)
			end = bytes.length;
		if (end < dataStart)
			end = dataStart;
		this.dataEnd = end;
	}

	/** 顶层容器：跳过头 8 字节（RIFF + size），数据从 form type 开始 */
	public static function root(bytes:Bytes):Chunk
	{
		var id = "";
		for (i in 0...4)
			id += String.fromCharCode(bytes.get(i));
		var size = bytes.get(4) | (bytes.get(5) << 8) | (bytes.get(6) << 16) | (bytes.get(7) << 24);
		return new Chunk(id, bytes, 8, size);
	}

	public inline function remaining():Int
	{
		return dataEnd - pos;
	}

	public inline function u8():Int
	{
		return bytes.get(pos++);
	}

	public inline function u16():Int
	{
		var v = bytes.get(pos) | (bytes.get(pos + 1) << 8);
		pos += 2;
		return v;
	}

	public inline function i16():Int
	{
		var v = u16();
		return v > 32767 ? v - 65536 : v;
	}

	public inline function u32():Int
	{
		var v = bytes.get(pos) | (bytes.get(pos + 1) << 8) | (bytes.get(pos + 2) << 16) | (bytes.get(pos + 3) << 24);
		pos += 4;
		return v;
	}

	public function str(length:Int):String
	{
		if (length <= 0)
			return "";
		var end = pos + length;
		if (end > dataEnd)
			end = dataEnd;
		var out = new StringBuf();
		while (pos < end)
			out.addChar(bytes.get(pos++));
		return out.toString();
	}

	/**
	 *  读取文本字段（INFO 的 INAM/ISFT 等，以及 phdr/inst/shdr 里的定长名称）。
	 *
	 *  SF2 规范只要求 ASCII，但现实里现代音色库用 UTF-8、老库用 Latin-1、
	 *  中文库还有用 GBK 的。这里只接受合法 UTF-8（ASCII 是它的子集）：
	 *  GBK 之类按字节硬转出来是一串乱码 + 豆腐块，不如返回空串，
	 *  交给上层退回文件名显示。
	 *
	 *  控制字符（定长字段里的 0x00 填充、GBK 首尾字节落进 0x80-0x9F 的 C1 区）
	 *  一并去掉，字体没有这些字形。
	 */
	public function text(length:Int):String
	{
		if (length <= 0)
			return "";
		var end = pos + length;
		if (end > dataEnd)
			end = dataEnd;
		if (end <= pos)
			return "";
		var start = pos;
		pos = end;
		if (!isUtf8(bytes, start, end))
			return "";
		var raw = bytes.getString(start, end - start);
		var out = new StringBuf();
		for (i in 0...raw.length)
		{
			var c = raw.charCodeAt(i);
			if (c < 0x20 || (c >= 0x7F && c <= 0x9F) || c == 0xFFFD)
				continue;
			out.addChar(c);
		}
		return out.toString();
	}

	/** 严格校验一段字节是否为合法 UTF-8（不接受超长编码、代理区、超过 U+10FFFF） */
	static function isUtf8(bytes:Bytes, start:Int, end:Int):Bool
	{
		var i = start;
		while (i < end)
		{
			var b = bytes.get(i);
			if (b < 0x80)
			{
				i++;
				continue;
			}
			var extra:Int;
			if (b >= 0xC2 && b <= 0xDF)
				extra = 1;
			else if (b >= 0xE0 && b <= 0xEF)
				extra = 2;
			else if (b >= 0xF0 && b <= 0xF4)
				extra = 3;
			else
				return false;
			if (i + extra >= end)
				return false;
			for (k in 1...extra + 1)
			{
				var c = bytes.get(i + k);
				if (c < 0x80 || c > 0xBF)
					return false;
			}
			i += extra + 1;
		}
		return true;
	}

	/** 读取下一个子块（id + u32 size），并跳过 RIFF 的偶数对齐 */
	public function child():Chunk
	{
		var id = str(4);
		var size = u32();
		var start = pos;
		var chunk = new Chunk(id, bytes, start, size);
		pos = start + size;
		if ((size & 1) != 0)
			pos++;
		if (pos > dataEnd)
			pos = dataEnd;
		return chunk;
	}
}

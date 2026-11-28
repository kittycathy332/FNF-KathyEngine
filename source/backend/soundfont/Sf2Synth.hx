package backend.soundfont;

/**
 *  SoundFont 采样合成器。
 *
 *  ----------------------------------------------------------------
 *  本文件是 spessasynth_core 4.4.12 的 Haxe 改写版。
 *  上游：https://github.com/spessasus/spessasynth_core
 *  上游版权归原作者 spessasus 所有，以 Apache License 2.0 授权；
 *  本文件同样以 Apache License 2.0 提供。
 *  对应的上游源文件：src/synthesizer/audio_engine/channel/midi_channel.ts
 *  + note_on.ts + note_off.ts + controller_change.ts + program_change.ts + render_voice.ts
 *  ----------------------------------------------------------------
 *
 *  负责“通道状态 + 声部管理 + 混音”，音色库由构造时传入，不再更换。
 *
 *  已经实现的 MIDI 语义：
 *    - 通道 10 固定鼓组；CC0 / CC32 选择 bank；ProgramChange
 *    - CC7 音量 / CC11 表情 / CC10 声像（单声道下混，只做轻微衰减）
 *    - CC64 延音踏板、CC120 / CC123 全部停音、CC121 复位控制器
 *    - 弯音轮（默认 ±2 半音）
 *    - 排他类（exclusiveClass）抢占
 *
 *  RPN/NRPN、调制轮、GS/XG SysEx、效果发送留给后续阶段。
 */
class Sf2Synth
{
	/** Note Off 后的最短音符长度（秒），防止极短音符只听到咔哒声 */
	static inline var MIN_NOTE_LENGTH_SEC = 0.03;
	/** 排他类抢占时的最短长度（秒） */
	static inline var MIN_EXCLUSIVE_LENGTH_SEC = 0.07;
	static inline var DRUM_CHANNEL = 9;

	public var bank(default, null):Sf2Bank;
	public var sampleRate(default, null):Int;
	public var voices:Array<Sf2Voice> = [];
	/** 采样声部上限，超过时抢占最旧的声部 */
	public var voiceLimit:Int = 512;
	/** 因为超出上限被丢弃 / 强制收尾的声部累计数（UI 统计用） */
	public var droppedVoices:Int = 0;
	/** 总增益，外部可调。采样本身按 -96dB 满量程标定，直接叠加会比波形合成轻很多，
	 *  这里给一个和波形路径大致齐平的补偿（约 +8dB）。 */
	public var masterGain:Float = 2.5;

	public var activeVoices(get, never):Int;

	function get_activeVoices():Int
	{
		return voices.length;
	}

	var programs:Array<Int> = [];
	var bankMSB:Array<Int> = [];
	var bankLSB:Array<Int> = [];
	var ccVolume:Array<Int> = [];
	var ccExpression:Array<Int> = [];
	var ccPan:Array<Int> = [];
	var bendValue:Array<Int> = [];
	var bendRange:Array<Float> = [];
	var sustainDown:Array<Bool> = [];
	var channelGain:Array<Float> = [];

	public function new(bank:Sf2Bank, sampleRate:Int)
	{
		this.bank = bank;
		this.sampleRate = sampleRate < 8000 ? 8000 : sampleRate;
		Gen.ensureLimits();
		Sf2Voice.ensureTables();
		for (i in 0...16)
		{
			programs.push(0);
			bankMSB.push(0);
			bankLSB.push(0);
			ccVolume.push(100);
			ccExpression.push(127);
			ccPan.push(64);
			bendValue.push(0);
			bendRange.push(2.0);
			sustainDown.push(false);
			channelGain.push(1.0);
		}
	}

	// ---------------------------------------------------------- 通道事件

	public function programChange(channel:Int, program:Int):Void
	{
		if (channel < 0 || channel > 15)
			return;
		programs[channel] = program & 0x7F;
	}

	public function controlChange(channel:Int, cc:Int, value:Int, sample:Int):Void
	{
		if (channel < 0 || channel > 15)
			return;
		switch (cc)
		{
			case 0:
				bankMSB[channel] = value;
			case 32:
				bankLSB[channel] = value;
			case 7:
				ccVolume[channel] = value;
				updateChannelGain(channel);
			case 11:
				ccExpression[channel] = value;
				updateChannelGain(channel);
			case 10:
				ccPan[channel] = value;
			case 64:
				var down = value >= 64;
				if (sustainDown[channel] && !down)
					releaseHeldVoices(channel, sample);
				sustainDown[channel] = down;
			case 120, 123:
				releaseAll(channel, sample);
			case 121:
				ccExpression[channel] = 127;
				ccVolume[channel] = 100;
				ccPan[channel] = 64;
				bendValue[channel] = 0;
				bendRange[channel] = 2.0;
				sustainDown[channel] = false;
				updateChannelGain(channel);
				updateChannelBend(channel);
			default:
		}
	}

	public function pitchBend(channel:Int, value:Int):Void
	{
		if (channel < 0 || channel > 15)
			return;
		bendValue[channel] = value;
		updateChannelBend(channel);
	}

	// ---------------------------------------------------------- 发声

	public function noteOn(channel:Int, note:Int, velocity:Int, sample:Int):Void
	{
		if (velocity <= 0)
		{
			noteOff(channel, note, sample);
			return;
		}
		if (note < 0 || note > 127 || channel < 0 || channel > 15)
			return;

		var bankNo = channel == DRUM_CHANNEL ? 128 : ((bankMSB[channel] << 7) | bankLSB[channel]);
		var preset = bank.getPreset(bankNo, programs[channel]);
		if (preset == null)
			return;

		var zones = bank.getZones(preset, note, velocity);
		if (zones.length == 0)
			return;

		// 排他类：同通道同组的旧声部先掐掉（踩镲闭/开、鼓组的长音）
		for (z in zones)
		{
			var ec = Gen.orDefault(z.gens, Gen.EXCLUSIVE_CLASS);
			if (ec <= 0)
				continue;
			killExclusive(channel, ec, sample);
		}

		for (z in zones)
		{
			if (voices.length >= voiceLimit)
				stealVoice();
			var v = Sf2Voice.create(z, note, velocity, sample, sampleRate);
			if (!v.active)
				continue;
			v.channel = channel;
			v.exclusiveClass = Gen.orDefault(z.gens, Gen.EXCLUSIVE_CLASS);
			v.chanGain = channelGain[channel] * masterGain;
			v.tuneRatio = currentBendRatio(channel);
			// 单声道下混：声像偏移一半就衰减一半。
			// GM 音色库普遍把同一个乐器拆成硬左 / 硬右两层，两层相加正好等于
			// 一个居中单层，不会因为下混白涨 3dB。
			var pan = Gen.orDefault(z.gens, Gen.PAN);
			v.panGain = 1.0 - 0.5 * Math.abs(pan) / 500.0;
			voices.push(v);
		}
	}

	public function noteOff(channel:Int, note:Int, sample:Int):Void
	{
		if (channel < 0 || channel > 15)
			return;
		var pedalled = sustainDown[channel];
		for (v in voices)
		{
			if (!v.active || v.channel != channel || v.note != note || v.releaseStart >= 0)
				continue;
			if (pedalled)
			{
				v.heldByPedal = true;
				continue;
			}
			var minEnd = v.start + Std.int(MIN_NOTE_LENGTH_SEC * sampleRate);
			v.releaseStart = sample < minEnd ? minEnd : sample;
		}
	}

	/** 释放某通道全部声部（不等待包络，直接进入衰减） */
	public function releaseAll(channel:Int, sample:Int):Void
	{
		for (v in voices)
		{
			if (!v.active || v.channel != channel || v.releaseStart >= 0)
				continue;
			v.heldByPedal = false;
			v.releaseStart = sample <= v.start ? v.start + 1 : sample;
		}
	}

	public function allNotesOff(sample:Int):Void
	{
		for (i in 0...16)
			releaseAll(i, sample);
	}

	/** 回到初始状态（seek / 重播时调用），已在发声的声部全部丢弃 */
	public function reset():Void
	{
		voices = [];
		for (i in 0...16)
		{
			programs[i] = 0;
			bankMSB[i] = 0;
			bankLSB[i] = 0;
			ccVolume[i] = 100;
			ccExpression[i] = 127;
			ccPan[i] = 64;
			bendValue[i] = 0;
			bendRange[i] = 2.0;
			sustainDown[i] = false;
			channelGain[i] = 1.0;
		}
	}

	// ---------------------------------------------------------- 混音

	/**
	 *  把声部数压回上限。
	 *
	 *  noteOn 里的抢占只能“挡住新声部”，已经堆起来的（比如从“无限制”切回自适应，
	 *  或者自适应刚把上限调低）不会自己消失——每个新音符抢掉一个，总数只是不再涨，
	 *  仍然停在几千个上，渲染耗时降不下来。所以每块渲染前再补一次主动裁剪。
	 *
	 *  优先让最旧的声部进入瞬时释放（避免爆音）；超出一倍以上时更旧的那部分直接丢弃，
	 *  因为这时候的首要目标是把 CPU 从过载里拉回来。
	 */
	public function trimVoices(limit:Int, sample:Int):Void
	{
		var n = voices.length;
		if (n <= limit)
			return;

		var drop = n - limit * 2;
		if (drop < 0)
			drop = 0;
		var releaseEnd = n - limit;
		var rel = sample;

		var write = 0;
		for (i in 0...n)
		{
			if (i < drop)
			{
				droppedVoices++;
				continue;
			}
			var v = voices[i];
			if (i < releaseEnd)
			{
				v.fastRelease = true;
				var at = rel <= v.start ? v.start + 1 : rel;
				if (v.releaseStart < 0 || v.releaseStart > at)
					v.releaseStart = at;
				droppedVoices++;
			}
			voices[write++] = v;
		}
		if (write < n)
			voices.splice(write, n - write);
	}

	/**
	 *  把本块所有声部叠加进 out。
	 *  @param out 长度 >= count 的混音缓冲
	 *  @param blockStart 本块起点对应的绝对采样点
	 */
	public function render(out:Array<Float>, blockStart:Int, count:Int):Void
	{
		if (voices.length == 0)
			return;
		var write = 0;
		var n = voices.length;
		for (i in 0...n)
		{
			var v = voices[i];
			if (!v.active)
				continue;
			if (v.render(out, blockStart, count))
			{
				if (write != i)
					voices[write] = v;
				write++;
			}
		}
		if (write < n)
			voices.splice(write, n - write);
	}

	// ---------------------------------------------------------- 内部

	function updateChannelGain(channel:Int):Void
	{
		var cb = Sf2Voice.valueToAttenCb(ccVolume[channel]) + Sf2Voice.valueToAttenCb(ccExpression[channel]);
		var g = Math.pow(10, -cb / 200);
		channelGain[channel] = g;
		var apply = g * masterGain;
		for (v in voices)
			if (v.active && v.channel == channel)
				v.chanGain = apply;
	}

	inline function currentBendRatio(channel:Int):Float
	{
		var value = bendValue[channel];
		if (value == 0)
			return 1;
		return Math.pow(2, (value / 8192.0) * bendRange[channel] / 12.0);
	}

	function updateChannelBend(channel:Int):Void
	{
		var ratio = currentBendRatio(channel);
		for (v in voices)
			if (v.active && v.channel == channel)
				v.tuneRatio = ratio;
	}

	function releaseHeldVoices(channel:Int, sample:Int):Void
	{
		for (v in voices)
		{
			if (!v.active || v.channel != channel || !v.heldByPedal)
				continue;
			v.heldByPedal = false;
			if (v.releaseStart < 0)
				v.releaseStart = sample <= v.start ? v.start + 1 : sample;
		}
	}

	function killExclusive(channel:Int, exclusiveClass:Int, sample:Int):Void
	{
		for (v in voices)
		{
			if (!v.active || v.channel != channel || v.exclusiveClass != exclusiveClass)
				continue;
			if (v.start > sample)
			{
				// 还没开始的声部直接丢弃
				v.active = false;
				continue;
			}
			v.fastRelease = true;
			var minEnd = v.start + Std.int(MIN_EXCLUSIVE_LENGTH_SEC * sampleRate);
			v.releaseStart = sample < minEnd ? minEnd : sample;
		}
	}

	/** 抢占：优先回收已进入释放、且最早触发的声部 */
	function stealVoice():Void
	{
		var best = -1;
		var bestScore = 0.0;
		for (i in 0...voices.length)
		{
			var v = voices[i];
			if (!v.active)
			{
				best = i;
				break;
			}
			var score = (v.releaseStart >= 0 ? 0.0 : 1e9) + v.start;
			if (best < 0 || score < bestScore)
			{
				best = i;
				bestScore = score;
			}
		}
		if (best >= 0)
			voices.splice(best, 1);
	}
}

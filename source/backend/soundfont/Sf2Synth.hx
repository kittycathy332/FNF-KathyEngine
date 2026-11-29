package backend.soundfont;

#if cpp
import sys.thread.Mutex;
import sys.thread.Semaphore;
import sys.thread.Thread;
#end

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
	/** 正常走完包络、自然结束的声部累计数（UI「已回收」用） */
	public var endedVoices:Int = 0;
	/**
	 *  总增益。由音色库自身的平均衰减现算（见 calibrateGain），外部仍可覆盖。
	 *
	 *  采样本身按满量程标定，但 GM 音色库普遍把每个乐器的 initialAttenuation
	 *  设到 300~400（EMU8000 单位，×0.4 后约 12~16 dB）给整首曲子留混音余量，
	 *  按文件值直出就比内置波形合成轻十几 dB。这里把这段余量补回来。
	 */
	public var masterGain:Float = 1;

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
		masterGain = calibrateGain();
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
		#if cpp
		// 构造发生在 UI 线程（加载音色库时），在这里把并行池铺好、缓冲分配好。
		// 绝不能等到音频回调里第一次需要并行时再创建线程（见 prepareWorkers 注释）。
		prepareWorkers();
		#end
	}

	/**
	 *  按音色库的实际响度校准补偿增益。
	 *
	 *  直接按文件值播放时，不同音色库能差出 15~20 dB：GM 库普遍把
	 *  initialAttenuation 设到 300~400（EMU8000 单位，约 12~16 dB）给整首曲子
	 *  留混音余量，另一些库则把采样直接拉到满量程、衰减为 0。
	 *  所以这里不套固定系数，而是抽查一批旋律预设，算出“中央 C、力度 100”
	 *  这个音真正会发出的电平（该音命中的**全部**区域相加，和渲染时一致），
	 *  取中位数后反推增益，让各种库的单音峰值都落在同一档。
	 *
	 *  只扫每个采样开头的一小段，不建解码缓存（见 Sf2Sample.peakIn）。
	 */
	function calibrateGain():Float
	{
		/** 单音峰值目标（混音前、未乘 fixedGain）。留一点余量，宁可略低于波形路径也不要削波 */
		var target = 0.6;
		var levels:Array<Float> = [];
		var velCb = Sf2Voice.valueToAttenCb(100);

		for (p in bank.presets)
		{
			if (p.bankMSB == 128 || p.isGMGSDrum)
				continue;
			var zones = bank.getZones(p, 60, 100);
			if (zones.length == 0)
				continue;
			var levelL = 0.0;
			var levelR = 0.0;
			for (z in zones)
			{
				var peak = z.sample.peakIn(16384) / 32768.0;
				if (peak <= 0)
					continue;
				var atten = Gen.orDefault(z.gens, Gen.INITIAL_ATTENUATION) + velCb;
				var pan = Gen.orDefault(z.gens, Gen.PAN);
				var g = peak * Math.pow(10, -atten / 200);
				var theta = (pan + 500) * (Math.PI / 2000);
				levelL += g * Math.cos(theta);
				levelR += g * Math.sin(theta);
			}
			var level = levelL > levelR ? levelL : levelR;
			if (level <= 0)
				continue;
			levels.push(level);
			if (levels.length >= 64)
				break;
		}

		if (levels.length == 0)
			return 2.5;
		levels.sort(function(a, b) return a < b ? -1 : (a > b ? 1 : 0));
		var median = levels[Std.int(levels.length / 2)];
		var gain = target / median;
		if (gain < 1)
			gain = 1;
		if (gain > 32)
			gain = 32;
		return gain;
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
				updateChannelPan(channel);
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
				updateChannelPan(channel);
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
			// GM 音色库把同一乐器拆成硬左 / 硬右两层，立体声输出下正好各占一边；
			// 这里再叠加通道 CC10 的声像偏移。
			v.basePan = Gen.orDefault(z.gens, Gen.PAN);
			applyPan(v, ccPan[channel]);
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
		#if cpp
		// 与渲染互斥：清空 voices 若发生在 worker 遍历中途，worker 会读到 null
		voiceLock.acquire();
		try
		{
			doReset();
		}
		catch (e:Dynamic)
		{
			voiceLock.release();
			throw e;
		}
		voiceLock.release();
		#else
		doReset();
		#end
	}

	function doReset():Void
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
		{
			endedVoices += n - write;
			voices.splice(write, n - write);
		}
	}

	/**
	 *  把本块所有声部叠加进左右声道缓冲。
	 *  @param outL / outR 长度 >= count 的混音缓冲
	 *  @param blockStart 本块起点对应的绝对采样点
	 */
	public function render(outL:Array<Float>, outR:Array<Float>, blockStart:Int, count:Int):Void
	{
		#if cpp
		// 渲染在音频线程，seek / 换音色库在 UI 线程：reset() 会把 voices 换成空数组，
		// 若正好落在 worker 遍历中途，worker 会读到 null（数组越界返回 null）。
		// 用一把锁把“渲染”与“结构性修改”隔开；锁只在渲染期间持有，代价是一个块。
		voiceLock.acquire();
		try
		{
			doRender(outL, outR, blockStart, count);
		}
		catch (e:Dynamic)
		{
			voiceLock.release();
			throw e;
		}
		voiceLock.release();
		#else
		doRender(outL, outR, blockStart, count);
		#end
	}

	function doRender(outL:Array<Float>, outR:Array<Float>, blockStart:Int, count:Int):Void
	{
		if (voices.length == 0)
			return;
		#if cpp
		// 声部之间完全独立（游标、包络、滤波状态都在各自对象里），所以可以按声部切片
		// 分给多个线程，最后把各自的混音缓冲相加。多核是这个量级唯一能拉回实时的办法。
		if (parallelVoices && voices.length >= parallelMinVoices && count <= MAX_PARALLEL_BLOCK && poolThreads.length > 0)
		{
			renderParallel(outL, outR, blockStart, count);
			return;
		}
		#end
		#if cpp
		serialBlocks++;
		#end
		var write = 0;
		var n = voices.length;
		for (i in 0...n)
		{
			var v = voices[i];
			if (!v.active)
				continue;
			if (v.render(outL, outR, blockStart, count))
			{
				if (write != i)
					voices[write] = v;
				write++;
			}
		}
		if (write < n)
		{
			endedVoices += n - write;
			voices.splice(write, n - write);
		}
	}

	// ---------------------------------------------------------- 并行渲染

	#if cpp
	/** 并行渲染采样声部 */
	public var parallelVoices:Bool = true;
	/** 低于这个声部数走串行，避免线程唤醒开销反而更慢 */
	public var parallelMinVoices:Int = 256;
	/** worker 数，0 = 按设备逻辑线程数自动（减掉主线程） */
	public var workerCount:Int = 0;
	/** 硬上限，0 = 跟随设备（不再固定 8，多核要榨干） */
	public var maxWorkers:Int = 0;
	/** 每个 worker 至少分到这么多声部才开线程，否则唤醒开销大于收益 */
	public var minVoicesPerWorker:Int = 32;
	/** 单块采样数上限，超过就不并行（缓冲按块分配） */
	static inline var MAX_PARALLEL_BLOCK:Int = 8192;

	var poolThreads:Array<Thread> = [];
	/**
	 *  每个 worker 一个启动信号量。
	 *
	 *  不能用“一个共享信号量 + release k 次”：操作系统唤醒的是任意 k 个等待线程，
	 *  而不是 id 为 0..k-1 的那 k 个。池比 k 大时（声部从高峰回落后 k 会变小），
	 *  被唤醒的可能是 id >= k 的线程，它们会拿上一块的旧分片去混音；而真正该跑的
	 *  0..k-1 号线程根本没醒，它们的缓冲已被主线程清零 → 这些声部整块静音。
	 *  听感就是“线程数一变就随机掉音/卡顿”。按 worker 单独发信号才能精确唤醒。
	 */
	var workerSem:Array<Semaphore> = [];
	var jobDone:Semaphore = null;
	var shardFrom:Array<Int> = [];
	var shardTo:Array<Int> = [];
	var shardL:Array<Array<Float>> = [];
	var shardR:Array<Array<Float>> = [];
	var scratchCount:Int = 0;
	var poolStopped:Bool = false;
	/** 保护 voices 结构：渲染（音频线程）与 reset / 换库（UI 线程）互斥 */
	var voiceLock:Mutex = new Mutex();	var exitSem:Semaphore = null;
	var jobBlockStart:Int = 0;
	var jobSamples:Int = 0;
	/** 上次并行渲染实际用的 worker 数（UI / 日志用） */
	public var activeWorkers(default, null):Int = 0;
	/** 走并行 / 串行渲染的块数累计，用来确认并行是否真的生效 */
	public var parallelBlocks(default, null):Int = 0;
	public var serialBlocks(default, null):Int = 0;

	/** 每个 worker 收到本块任务的时间戳，用来量“唤醒延迟” */
	var wakeStamp:Array<Float> = [];
	/** 唤醒延迟滑动平均（ms） */
	var wakeAvgMs:Float = 0;
	/**
	 *  并行度上限，0 = 不限制。
	 *
	 *  唤醒 31 个线程不是免费的：在负载重、开了省电策略或跑在虚拟机里的机器上，
	 *  一次唤醒要几毫秒，31 个就是上百毫秒——这时多给 worker 只会更慢。
	 *  所以按实测唤醒延迟自动下调并行度，负载恢复后再逐步加回去。
	 */
	var kCap:Int = 0;

	function workerLoop(id:Int):Void
	{
		while (true)
		{
			workerSem[id].acquire();
			if (poolStopped)
				break;
			wakeStamp[id] = haxe.Timer.stamp();
			var bl = shardL[id];
			var br = shardR[id];
			var to = shardTo[id];
			var begin = shardFrom[id];
			var bs = jobBlockStart;
			var n = jobSamples;
			// 无论如何都要 release：worker 里抛异常而没发完成信号的话，
			// 主线程会永远阻塞在 jobDone 上（表现为整个游戏卡死）
			try
			{
				for (i in begin...to)
				{
					var v = voices[i];
					// 兜底：数组在极端情况下被换掉时宁可少混一个声部，也不要抛到线程外
					if (v == null)
						break;
					if (v.active)
						v.render(bl, br, bs, n);
				}
			}
			catch (e:Dynamic)
			{
				trace('Sf2Synth worker $id failed: $e');
			}
			jobDone.release();
		}
		if (exitSem != null)
			exitSem.release();
	}

	static var coreCache:Int = 0;

	/** 逻辑核数（Windows 读环境变量，其它平台读 /proc/cpuinfo），失败时给 4 */
	static function detectCores():Int
	{
		if (coreCache > 0)
			return coreCache;
		#if windows
		var env = Sys.getEnv("NUMBER_OF_PROCESSORS");
		if (env != null && env.length > 0)
		{
			var n = Std.parseInt(env);
			if (n > 0)
			{
				coreCache = n;
				return n;
			}
		}
		#else
		try
		{
			var n = 0;
			for (line in sys.io.File.getContent("/proc/cpuinfo").split("\n"))
				if (line.indexOf("processor") == 0)
					n++;
			if (n > 0)
			{
				coreCache = n;
				return n;
			}
		}
		catch (e:Dynamic) {}
		#end
		coreCache = 4;
		return 4;
	}

	function ensurePool(target:Int):Void
	{
		if (jobDone == null)
			jobDone = new Semaphore(0);
		while (poolThreads.length < target)
		{
			var id = poolThreads.length;
			shardFrom.push(0);
			shardTo.push(0);
			shardL.push([]);
			shardR.push([]);
			// 信号量必须先于线程建好：线程一启动就会 acquire 它
			workerSem.push(new Semaphore(0));
			wakeStamp.push(0.0);
			poolThreads.push(Thread.create(function() workerLoop(id)));
		}
	}

	/** 每块预分配的采样数（对应 MidiStreamPlayer 的 CHUNK_SAMPLES） */
	static inline var PREALLOC_SAMPLES:Int = 2048;

	/**
	 *  预热并行渲染池。**必须在 UI 线程调用，绝不能出现在音频回调里。**
	 *
	 *  线程创建（Thread.create 要挂接 GC、初始化线程环境）和分片缓冲的分配
	 *  单次就要零点几到几毫秒；并行度 k 是跟着声部数变的，一旦音频回调里
	 *  第一次需要 k=31，就会当场建 30 个线程 + 分配 30 份缓冲，这一块渲染
	 *  直接冲到十几到几十毫秒。OpenAL 队列被抽干的瞬间就是可听到的卡顿/丢音，
	 *  而且触发时机取决于声部数何时跨过阈值，表现出来就是“线程数一变就有概率爆音”。
	 *
	 *  所以池和缓冲都在构造时（UI 线程）一次性备好，渲染时只剩分区、唤醒、求和。
	 */
	public function prepareWorkers(?samples:Int):Void
	{
		if (samples == null || samples < 1)
			samples = PREALLOC_SAMPLES;
		if (samples > MAX_PARALLEL_BLOCK)
			samples = MAX_PARALLEL_BLOCK;

		var k = workerCount > 0 ? workerCount : detectCores() - 1;
		if (maxWorkers > 0 && k > maxWorkers)
			k = maxWorkers;
		if (k < 1)
			k = 1;
		ensurePool(k);

		for (w in 0...poolThreads.length)
		{
			var bl = shardL[w];
			var br = shardR[w];
			if (bl.length >= samples)
				continue;
			bl = new Array<Float>();
			br = new Array<Float>();
			for (i in 0...samples)
			{
				bl.push(0.0);
				br.push(0.0);
			}
			shardL[w] = bl;
			shardR[w] = br;
		}
	}

	function renderParallel(outL:Array<Float>, outR:Array<Float>, blockStart:Int, count:Int):Void
	{
		parallelBlocks++;
		var n = voices.length;
		// 默认跟随设备：逻辑线程数减 1（留一个给音频/UI 线程）。
		// 不设固定上限，但要求每个 worker 至少分到 minVoicesPerWorker 个声部，
		// 否则线程唤醒和汇总的开销会盖过并行收益。
		var k = workerCount > 0 ? workerCount : detectCores() - 1;
		if (maxWorkers > 0 && k > maxWorkers)
			k = maxWorkers;
		var byVoices = Std.int(n / minVoicesPerWorker);
		if (k > byVoices)
			k = byVoices;
		if (k < 1)
			k = 1;
		if (k > n)
			k = n;
		// 池已在构造时预热（prepareWorkers）。这里绝不能再建线程：
		// 音频回调里创建线程/分配缓冲会让这一块超时，OpenAL 队列见底 → 卡顿/丢音。
		if (k > poolThreads.length)
			k = poolThreads.length;
		// 唤醒延迟过高时压下来的并行度上限（见 kCap 注释）
		if (kCap > 0 && k > kCap)
			k = kCap;
		activeWorkers = k;

		// 注意：缓冲必须按“每个 worker”单独检查是否够长。
		// 声部数上涨时 k 会跟着变大，新加入的 worker 分片是空数组；如果只按
		// 全局 scratchCount 判断，新分片就会越界写 → worker 抛异常 → 主线程
		// 永远等不到 jobDone，表现为音频线程彻底卡死。
		var per = Std.int((n + k - 1) / k);
		for (w in 0...k)
		{
			var from = w * per;
			var to = from + per;
			if (to > n)
				to = n;
			shardFrom[w] = from;
			shardTo[w] = to;

			var bl = shardL[w];
			var br = shardR[w];
			if (bl.length < count)
			{
				bl = new Array<Float>();
				br = new Array<Float>();
				for (i in 0...count)
				{
					bl.push(0.0);
					br.push(0.0);
				}
				shardL[w] = bl;
				shardR[w] = br;
			}
			else
			{
				for (i in 0...count)
				{
					bl[i] = 0;
					br[i] = 0;
				}
			}
		}

		jobBlockStart = blockStart;
		jobSamples = count;
		// 精确唤醒 0..k-1 号 worker（共享信号量会唤醒任意 k 个，见 workerSem 注释）
		var tRelease = haxe.Timer.stamp();
		for (w in 0...k)
			workerSem[w].release();
		for (w in 0...k)
			jobDone.acquire();

		// 量一次“从发出任务到 worker 真正开跑”的延迟：负载重 / 虚拟机 / 省电策略下
		// 这个值可以到几毫秒，31 个 worker 叠起来就是上百毫秒，比干活本身还贵。
		var maxLat = 0.0;
		for (w in 0...k)
		{
			var lat = (wakeStamp[w] - tRelease) * 1000;
			if (lat > maxLat)
				maxLat = lat;
		}
		wakeAvgMs = wakeAvgMs <= 0 ? maxLat : wakeAvgMs * 0.85 + maxLat * 0.15;
		if (wakeAvgMs > 2.0 && k > 2)
			kCap = Std.int(Math.max(2, k * 0.75));
		else if (wakeAvgMs < 0.4 && kCap > 0)
		{
			// 延迟恢复后一步步放开，避免来回震荡
			kCap++;
			if (kCap >= poolThreads.length)
				kCap = 0;
		}

		for (w in 0...k)
		{
			var bl = shardL[w];
			var br = shardR[w];
			for (i in 0...count)
			{
				outL[i] += bl[i];
				outR[i] += br[i];
			}
		}

		// 声部数组结构的收拾放回主线程做，worker 只负责算
		var write = 0;
		for (i in 0...n)
		{
			var v = voices[i];
			if (!v.active)
				continue;
			if (write != i)
				voices[write] = v;
			write++;
		}
		if (write < n)
		{
			endedVoices += n - write;
			voices.splice(write, n - write);
		}
	}

	/** 结束并行 worker（换音色库 / 销毁时调用，否则线程会一直挂着等信号） */
	public function disposeWorkers():Void
	{
		if (poolThreads.length == 0)
			return;
		if (exitSem == null)
			exitSem = new Semaphore(0);
		// 等正在渲染的那块结束，避免停线程时 worker 还在动声部
		voiceLock.acquire();
		poolStopped = true;
		for (w in 0...poolThreads.length)
			workerSem[w].release();
		for (w in 0...poolThreads.length)
			exitSem.acquire();
		poolThreads = [];
		voiceLock.release();
	}
	#end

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

	/** CC10：把通道声像叠加到音色自带声像上，重算左右增益 */
	function updateChannelPan(channel:Int):Void
	{
		var cc = ccPan[channel];
		for (v in voices)
			if (v.active && v.channel == channel)
				applyPan(v, cc);
	}

	/** 等功率声像：pan=0 时左右各 0.707（-3dB），硬左 / 硬右时只有一侧 */
	static function applyPan(v:Sf2Voice, cc:Int):Void
	{
		var pan = v.basePan + (cc - 64) * (500.0 / 64);
		if (pan < -500)
			pan = -500;
		else if (pan > 500)
			pan = 500;
		var theta = (pan + 500) * (Math.PI / 2000);
		v.panL = Math.cos(theta);
		v.panR = Math.sin(theta);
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

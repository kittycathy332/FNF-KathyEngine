package states;

import backend.MusicBeatState;
import backend.Paths;
import backend.Language;
import backend.ClientPrefs;
import backend.midi.MidiFilePicker;
import backend.midi.MidiStream;
import backend.midi.MidiStreamPlayer;
import backend.midi.MidiSynth;
import backend.midi.Spectrum;
import backend.soundfont.Sf2Bank;
#if android
import mobile.backend.StorageUtil;
#end
import backend.soundfont.Sf2Reader;
import flixel.FlxSprite;
import flixel.text.FlxText;
import flixel.math.FlxMath;
import flixel.util.FlxColor;
import mobile.backend.TouchUtil;
import openfl.display.BitmapData;

/**
 *  独立的 MIDI 播放器界面（非 SubState）。
 *  聚焦播放：文件选择、播放状态、进度、实时波形。
 */
class MidiPlayerState extends MusicBeatState
{
	static inline var WAVE_W:Int = 600;
	static inline var WAVE_H:Int = 140;
	static inline var BAR_W:Int = 600;
	/** 播放器全局字体：默认 unifont（覆盖 CJK、16px 网格最锐利），语言包可覆盖 */
	static var uiFont:String = null;

	inline function tr(key:String, ?params:Array<String>):String
	{
		return Language.get(key, params);
	}

	inline function fontPath():String
	{
		if (uiFont == null)
		{
			var configured = Language.get('midi_font');
			uiFont = (configured == null || configured == 'midi_font') ? 'unifont-18.0.01.otf' : configured;
		}
		return Paths.font(uiFont);
	}

	var player:MidiStreamPlayer = null;
	/** 已加载的 MIDI 原始字节/名称，用于切换采样率时无损重建 */
	var currentBytes:haxe.io.Bytes = null;
	var currentName:String = "untitled.mid";
	var status:String = Language.get('midi_status_ready');
	var lastFinished:Bool = false;
	var unlimitedVoices:Bool = false;

	var titleText:FlxText;
	var statusText:FlxText;
	var fileText:FlxText;
	var timeText:FlxText;
	var leftInfoText:FlxText;
	var rightInfoText:FlxText;
	var hintText:FlxText;
	var poweredText:FlxText;

	var progressBg:FlxSprite;
	var progressFill:FlxSprite;
	var progressHead:FlxSprite;
	var displayProgress:Float = 0;
	/** 正在拖动进度条：拖动期间音频照常播放，松手才真正跳转 */
	var dragging:Bool = false;	/** 拖动到的目标比例 0..1 */
	var dragProgress:Float = 0;
	var measuredFps:Float = 0;

	var waveSprite:FlxSprite;
	var waveBitmap:BitmapData;
	var waveTick:Int = 0;

	// ---- 可视化 ----
	/** 柱状图段数（对数分频，约 40Hz~16kHz） */
	static inline var BAR_COUNT:Int = 24;
	/** 柱子最高能长到的高度（像素），从屏幕底边往上 */
	static inline var BAR_MAX_H:Float = 360;
	/** 频谱刷新间隔（秒） */
	static inline var SPECTRUM_INTERVAL:Float = 0.05;

	var bars:Array<FlxSprite> = [];
	var barTargets:Array<Float> = [];
	var fftSamples:Array<Float> = [];
	var spectrumTimer:Float = 0;
	/** false = 波形，true = 柱状 */
	var barMode:Bool = false;
	/** 上一帧是否处于“实时余量不足”状态，避免每帧重设文本 */
	var lastOverloaded:Bool = false;

	// 按钮：两行等宽网格，第一行播放控制，第二行设置
	static inline var BTN_W:Int = 176;
	static inline var BTN_H:Int = 42;
	static inline var BTN_GAP:Int = 16;
	static inline var BTN_ROW1_Y:Float = 492;

	var openBtn:MidiButton;
	var pauseBtn:MidiButton;
	var stopBtn:MidiButton;
	var backBtn:MidiButton;
	var voiceModeBtn:MidiButton;
	var sampleRateBtn:MidiButton;
	var gainBtn:MidiButton;
	var visualBtn:MidiButton;
	var bankBtn:MidiButton;
	/** 增益模式状态（player 重建时恢复） */
	var autoGainEnabled:Bool = false;

	// ---- 音色库 ----
	/** 已载入的采样器音色库；null 表示用内置波形合成 */
	var currentBank:Sf2Bank = null;
	/** 音色库文件名：INAM 里没有可用的名字（GBK 等非 UTF-8 编码）时拿它顶替显示 */
	var currentBankFileName:String = "";
	var bankLoading:Bool = false;
	/** 后台线程解析结果（cpp 下解析 30MB+ 的音色库要几秒，不能占主线程） */
	var pendingBank:Sf2Bank = null;
	var pendingBankError:String = null;
	var pendingBankDone:Bool = false;
	/** 正在解析的音色库文件名（后台线程只回传解析结果，名字在主线程这一侧记） */
	var pendingBankFileName:String = "";

	#if android
	// ---- 内置音色库浏览器 ----
	// 国产 ROM 的文件选择器按「扩展名→MIME」白名单过滤，.sf2 映射不到 MIME 就整行不可选、
	// 选中也返回 RESULT_CANCELED，改 intent 也没用。所以这里完全绕开系统选择器：
	// 应用已声明 MANAGE_EXTERNAL_STORAGE，直接扫常见目录列出来给用户点。
	static inline var BROWSE_ROWS = 6;
	/** 扫描根目录与对应的最大递归深度（越界/无权限的目录会被静默跳过） */
	static var SCAN_ROOTS:Array<String> = [
		'/storage/emulated/0/Download',
		'/storage/emulated/0/Documents',
		'/storage/emulated/0/Music',
		'/storage/emulated/0'
	];
	static var SCAN_DEPTHS:Array<Int> = [3, 2, 2, 0];

	var browseFiles:Array<String> = [];
	var browsePage:Int = 0;
	var browseOpen:Bool = false;
	var browseRows:Array<MidiButton> = [];
	var browsePrev:MidiButton = null;
	var browseNext:MidiButton = null;
	var browseClose:MidiButton = null;
	var browseBackdrop:FlxSprite = null;
	var browseTitle:FlxText = null;
	#end

	/**
	 *  采样率切换档位，索引对应 SAMPLE_RATES。
	 *  96k 只是内部过采样：OpenAL / 浏览器混音器最终仍会重采样到设备速率（多为 48k），
	 *  渲染耗时接近翻倍，所以放在最后、默认不进。
	 */
	static final SAMPLE_RATES:Array<Int> = [22050, 44100, 48000, 96000];
	var sampleRateIndex:Int = 2; // 默认 48000

	override function create():Void
	{
		super.create();

		// 主菜单音乐会跨 State 持续播放，进播放器后只停止，不销毁
		// destroy 会让 FlxG.sound 全局系统失效，返回主菜单后其它音效也播不出来
		if (FlxG.sound.music != null)
			FlxG.sound.music.stop();

		var bg = new FlxSprite().makeGraphic(FlxG.width, FlxG.height, 0xFF101018);
		bg.scrollFactor.set();
		add(bg);

		// 柱状可视化：24 根从屏幕底边长出来的柱子，加在背景之后、其它 UI 之前，
		// 所以按钮/文字会压在柱子上，柱子只当背景层用。
		var slot = FlxG.width / BAR_COUNT;
		for (i in 0...BAR_COUNT)
		{
			var w = Std.int(slot * 0.68);
			var bar = new FlxSprite(Std.int(slot * i + (slot - w) * 0.5), FlxG.height - BAR_MAX_H).makeGraphic(w, Std.int(BAR_MAX_H), 0xFF57F287);
			// 以底边为锚点缩放，scale.y 变大就向上长
			bar.origin.set(0, BAR_MAX_H);
			bar.scale.y = 0;
			bar.alpha = 0.30;
			bar.scrollFactor.set();
			bar.visible = false;
			add(bar);
			bars.push(bar);
			barTargets.push(0.0);
		}
		for (i in 0...Spectrum.FFT_SIZE)
			fftSamples.push(0.0);

		titleText = new FlxText(0, 28, 0, tr('midi_title'), 32);
		titleText.setFormat(fontPath(), 32, FlxColor.WHITE, CENTER, FlxTextBorderStyle.NONE);
		titleText.screenCenter(X);
		titleText.scrollFactor.set();
		add(titleText);

		statusText = new FlxText(0, 78, 0, "", 16);
		statusText.setFormat(fontPath(), 16, 0xFF57F287, CENTER, FlxTextBorderStyle.NONE);
		statusText.screenCenter(X);
		statusText.scrollFactor.set();
		add(statusText);

		fileText = new FlxText(0, 106, 0, "", 16);
		fileText.setFormat(fontPath(), 16, 0xFFBBBBBB, CENTER, FlxTextBorderStyle.NONE);
		fileText.screenCenter(X);
		fileText.scrollFactor.set();
		add(fileText);

		progressBg = new FlxSprite(0, 142).makeGraphic(BAR_W, 18, 0xFF222233);
		progressBg.scrollFactor.set();
		progressBg.screenCenter(X);
		add(progressBg);

		// 贴图建成白色，靠 color 染色——拖动预览时要把填充切成白色，
		// 如果直接画成绿色就没法再变白了
		progressFill = new FlxSprite(progressBg.x, progressBg.y).makeGraphic(BAR_W, 18, 0xFFFFFFFF);
		progressFill.color = 0xFF57F287;
		progressFill.origin.x = 0;
		progressFill.scale.x = 0;
		progressFill.scrollFactor.set();
		add(progressFill);

		progressHead = new FlxSprite(progressBg.x, progressBg.y).makeGraphic(6, 18, 0xFFFFFFFF);
		progressHead.scrollFactor.set();
		add(progressHead);

		timeText = new FlxText(0, 168, 0, "", 16);
		timeText.setFormat(fontPath(), 16, FlxColor.WHITE, CENTER, FlxTextBorderStyle.NONE);
		timeText.screenCenter(X);
		timeText.scrollFactor.set();
		add(timeText);

		waveBitmap = new BitmapData(WAVE_W, WAVE_H, true, 0x00000000);
		waveSprite = new FlxSprite(0, 204);
		waveSprite.pixels = waveBitmap;
		waveSprite.screenCenter(X);
		waveSprite.scrollFactor.set();
		add(waveSprite);

		// 左右信息面板：左侧玩法统计，右侧线程/渲染/元数据。
		// unifont 16px，无描边（点阵字体描边会糊）。
		leftInfoText = new FlxText(16, 58, 300, "", 16);
		leftInfoText.setFormat(fontPath(), 16, 0xFF57F287, LEFT, FlxTextBorderStyle.NONE);
		leftInfoText.scrollFactor.set();
		add(leftInfoText);

		rightInfoText = new FlxText(FlxG.width - 316, 58, 300, "", 16);
		// 也用 LEFT：配合 pad() 的固定列宽，标签列与数值列都能逐行对齐
		rightInfoText.setFormat(fontPath(), 16, 0xFF57F287, LEFT, FlxTextBorderStyle.NONE);
		rightInfoText.scrollFactor.set();
		add(rightInfoText);

		// 5 列等宽网格：第一行播放控制（打开 / 暂停 / 停止 / 返回 / 音色库），
		// 第二行设置（采样率 / 声部 / 增益 / 可视化）。两行共用同一列宽和起点。
		var gridX = (FlxG.width - (BTN_W * 5 + BTN_GAP * 4)) * 0.5;
		var col = BTN_W + BTN_GAP;
		var row2Y = BTN_ROW1_Y + BTN_H + 12;

		openBtn = new MidiButton(this, gridX, BTN_ROW1_Y, BTN_W, BTN_H, tr('midi_btn_open'), fontPath());
		pauseBtn = new MidiButton(this, gridX + col, BTN_ROW1_Y, BTN_W, BTN_H, tr('midi_btn_pause'), fontPath());
		stopBtn = new MidiButton(this, gridX + col * 2, BTN_ROW1_Y, BTN_W, BTN_H, tr('midi_btn_stop'), fontPath());
		backBtn = new MidiButton(this, gridX + col * 3, BTN_ROW1_Y, BTN_W, BTN_H, tr('midi_btn_back'), fontPath());
		// 音色库按钮：只表达“载入 / 卸载”，库名放在右侧信息栏里
		bankBtn = new MidiButton(this, gridX + col * 4, BTN_ROW1_Y, BTN_W, BTN_H, bankLabel(), fontPath());

		// 采样率按钮：从存档恢复档位（找不到时默认 48000）
		var savedRate = ClientPrefs.data.midiSampleRate;
		sampleRateIndex = SAMPLE_RATES.indexOf(savedRate);
		if (sampleRateIndex < 0)
			sampleRateIndex = 2;

		sampleRateBtn = new MidiButton(this, gridX, row2Y, BTN_W, BTN_H, sampleRateLabel(), fontPath());
		voiceModeBtn = new MidiButton(this, gridX + col, row2Y, BTN_W, BTN_H, tr('midi_voices_auto'), fontPath());
		// 增益模式按钮：默认固定增益（高 NPS 响度稳定），可切到自动衰减
		gainBtn = new MidiButton(this, gridX + col * 2, row2Y, BTN_W, BTN_H, gainLabel(), fontPath());
		visualBtn = new MidiButton(this, gridX + col * 3, row2Y, BTN_W, BTN_H, tr('midi_visual_wave'), fontPath());

		hintText = new FlxText(0, FlxG.height - 48, 0, tr('midi_hint'), 16);
		hintText.setFormat(fontPath(), 16, 0xFF666666, CENTER, FlxTextBorderStyle.NONE);
		hintText.screenCenter(X);
		hintText.scrollFactor.set();
		add(hintText);

		// 右下角第三方署名：SF2 采样合成引擎是 spessasynth_core 的 Haxe 移植。
		// 24px Furore，宽度自适应，位置由 updateTextUI 每帧贴到右下角。
		poweredText = new FlxText(0, 0, 0, '', 24);
		poweredText.setFormat(Paths.font('Furore-2.otf'), 24, 0xFF5A5A70, LEFT, FlxTextBorderStyle.NONE);
		poweredText.scrollFactor.set();
		add(poweredText);

		updateTextUI();
		drawWave();
	}

	override function update(elapsed:Float):Void
	{
		super.update(elapsed);

		// 实测 FPS（指数平滑），避免用 FlxG.framerate 那个设定值
		if (elapsed > 0)
		{
			var instant = 1.0 / elapsed;
			measuredFps = measuredFps <= 0 ? instant : measuredFps * 0.9 + instant * 0.1;
		}

		// 进度条与所有文本每帧刷新；数值直接读 stream 的实时状态，
		// 不依赖 Note 事件回调，因此 NPS/Beat/耗时等能连续变化。
		if (pendingBankDone)
			applyLoadedBank();
		updateProgressVisual(elapsed);
		updateTextUI();

		if (player != null)
		{
			player.update();
			if (player.finished && !lastFinished)
			{
				status = tr('midi_status_finished');
				lastFinished = true;
			}
			if (++waveTick % 2 == 0)
				drawWave();
		}

		// 进度条只做“拖动预览”：按下记录目标位置，拖动中只更新显示，
		// 松手才真正 seek——这样拖动时当前音频不会被切断
		if (player != null)
		{
			#if desktop
			if (FlxG.mouse.justPressed && FlxG.mouse.overlaps(progressBg, FlxG.camera))
			{
				dragging = true;
				dragProgress = pointerRatio(FlxG.mouse.x);
			}
			if (dragging)
			{
				dragProgress = pointerRatio(FlxG.mouse.x);
				if (FlxG.mouse.justReleased)
				{
					dragging = false;
					commitSeek(dragProgress);
				}
			}
			#else
			if (TouchUtil.justPressed && TouchUtil.overlaps(progressBg, FlxG.camera))
			{
				dragging = true;
				dragProgress = pointerRatio(TouchUtil.touch.x);
			}
			if (dragging)
			{
				dragProgress = pointerRatio(TouchUtil.touch.x);
				if (TouchUtil.justReleased)
				{
					dragging = false;
					commitSeek(dragProgress);
				}
			}
			#end
		}

		if (openBtn.hit())
			openFile();

		#if android
		// 音色库列表打开时独占输入，避免点列表行时同时触发下面的按钮
		if (browseOpen)
		{
			updateSoundfontBrowser();
			updateBars(elapsed);
			return;
		}
		#end

		// 键盘只留空格：暂停 / 继续。其余操作全部走按钮，避免和引擎其它按键冲突
		#if desktop
		if (FlxG.keys.justPressed.SPACE || pauseBtn.hit())
		#else
		if (pauseBtn.hit())
		#end
		{
			togglePause();
		}

		if (stopBtn.hit())
			stopPlayback();

		if (voiceModeBtn.hit())
			toggleVoiceMode();

		if (sampleRateBtn.hit())
			cycleSampleRate();

		if (gainBtn.hit())
			toggleGain();

		if (backBtn.hit())
			goBack();

		if (bankBtn.hit())
			toggleBank();

		if (visualBtn.hit())
			toggleVisual();

		updateBars(elapsed);
		updateRealtimeHint();
		refreshButtons();
	}

	function toggleVoiceMode():Void
	{
		unlimitedVoices = !unlimitedVoices;
		if (player != null)
		{
			player.unlimitedVoices = unlimitedVoices;
			player.autoGain = autoGainEnabled;
		}
		voiceModeBtn.setText(unlimitedVoices ? tr('midi_voices_unlimited') : tr('midi_voices_auto'));
		updateTextUI();
	}

	/** 暂停 / 继续；暂停中按钮文案变成“继续” */
	function togglePause():Void
	{
		if (player == null)
			return;
		if (player.paused)
			player.resume();
		else
			player.pause();
	}

	/** 切换可视化：波形（中间区域）/ 柱状（屏幕底部背景层） */
	function toggleVisual():Void
	{
		barMode = !barMode;
		visualBtn.setText(tr(barMode ? 'midi_visual_bars' : 'midi_visual_wave'));
		waveSprite.visible = !barMode;
		for (b in bars)
			b.visible = barMode;
		if (barMode)
			spectrumTimer = SPECTRUM_INTERVAL; // 切过去立刻出一帧
	}

	/**
	 *  柱状图：每 50ms 算一次频谱目标高度，柱子按帧去追赶。
	 *  上升直接到位、回落按帧衰减，观感上更接近常见播放器的柱状图。
	 */
	function updateBars(elapsed:Float):Void
	{
		if (barMode)
		{
			spectrumTimer += elapsed;
			if (spectrumTimer >= SPECTRUM_INTERVAL)
			{
				spectrumTimer = 0;
				refreshBarTargets();
			}
		}
		for (i in 0...BAR_COUNT)
		{
			var bar = bars[i];
			var target = barTargets[i];
			var cur = bar.scale.y;
			bar.scale.y = target > cur ? target : cur * 0.88;
		}
	}

	/**
	 *  实时余量提示：一块的渲染耗时超过这块音频本身的时长时，音频线程就追不上，
	 *  必然出现缓冲见底 / 卡顿。此时把底部键位提示换成告警（正常情况恢复原提示）。
	 */
	function updateRealtimeHint():Void
	{
		var over = player != null && player.playing && player.lastRenderMs > player.chunkMs * 1.15;
		if (over == lastOverloaded)
			return;
		lastOverloaded = over;
		hintText.text = over ? tr('midi_realtime_warn') : tr('midi_hint');
		hintText.color = over ? 0xFFFF9F43 : 0xFF666666;
		hintText.screenCenter(X);
	}

	function refreshBarTargets():Void	{
		if (player == null || !player.playing)
		{
			for (i in 0...BAR_COUNT)
				barTargets[i] = 0;
			return;
		}
		player.stream.copyLatest(fftSamples, Spectrum.FFT_SIZE);
		Spectrum.analyze(fftSamples, player.sampleRate, BAR_COUNT, barTargets);
	}

	/** 每帧刷新按钮状态：悬停提亮、按下压暗、禁用变暗 */
	function refreshButtons():Void
	{
		// 没有 MIDI 时“停止”没有意义；音色库解析中不接受再次点击
		stopBtn.enabled = player != null;
		// 只有在播放或暂停时“暂停 / 继续”才有意义
		pauseBtn.enabled = player != null && (player.playing || player.paused);
		bankBtn.enabled = !bankLoading;

		var pauseLabel = (player != null && player.paused) ? tr('midi_btn_resume') : tr('midi_btn_pause');
		if (pauseBtn.text.text != pauseLabel)
			pauseBtn.setText(pauseLabel);

		openBtn.syncVisual();
		pauseBtn.syncVisual();
		stopBtn.syncVisual();
		backBtn.syncVisual();
		voiceModeBtn.syncVisual();
		sampleRateBtn.syncVisual();
		gainBtn.syncVisual();
		visualBtn.syncVisual();
		bankBtn.syncVisual();
	}

	/** 把指针横坐标换算成 0..1 的进度比例 */
	function pointerRatio(x:Float):Float
	{
		return FlxMath.bound((x - progressBg.x) / BAR_W, 0, 1);
	}

	/** 松手后真正跳转到拖动位置 */
	function commitSeek(ratio:Float):Void
	{
		if (player == null)
			return;
		try
		{
			player.seek(ratio * player.duration);
			displayProgress = player.progress;
			lastFinished = false;
			status = tr('midi_status_playing');
		}
		catch (e:Dynamic)
		{
			status = tr('midi_status_seek_failed');
			trace('MIDI seek failed: $e');
		}
		updateTextUI();
		drawWave();
	}

	function openFile():Void
	{
		if (player != null)
		{
			// dispose 而非 stop：cpp 下 worker 线程池必须被通知回收，否则反复打开
			// MIDI 会累积僵尸线程，Android 上很快耗尽调度资源
			player.dispose();
			player = null;
		}
		currentBytes = null;
		status = tr('midi_status_choosing');
		lastFinished = false;
		updateTextUI();

		MidiFilePicker.pick(
			function(bytes:haxe.io.Bytes, name:String)
			{
				try
				{
					currentBytes = bytes;
					currentName = name;
					player = MidiStreamPlayer.fromBytes(bytes, currentSampleRate(), name);
					player.unlimitedVoices = unlimitedVoices;
					player.autoGain = autoGainEnabled;
					if (currentBank != null)
						player.bank = currentBank;
					player.play();
					displayProgress = 0;
					status = tr('midi_status_playing');
					lastFinished = false;
				}
				catch (e:Dynamic)
				{
					var msg = Std.string(e);
					if (msg.length > 64)
						msg = msg.substr(0, 64);
					status = tr('midi_status_load_failed', [msg]);
					trace('MIDI load failed: $e');
				}
				updateTextUI();
			},
			function()
			{
				status = tr('midi_status_cancelled');
				updateTextUI();
			},
			function()
			{
				status = tr('midi_status_read_failed');
				updateTextUI();
			},
			// MIDI 只列音频类（显式给，不能靠默认值）
			"audio/midi"
		);
	}

	function stopPlayback():Void
	{
		if (player == null)
			return;
		dragging = false;
		player.dispose();
		player = null;
		currentBytes = null;
		status = tr('midi_status_stopped');
		updateTextUI();
		drawWave();
	}

	function goBack():Void
	{
		if (player != null)
		{
			player.dispose();
			player = null;
		}
		currentBytes = null;
		// 音色库动辄几十上百 MB，离开界面就释放
		currentBank = null;
		pendingBank = null;
		// 恢复进播放器前停掉的主菜单音乐
		if (FlxG.sound.music != null && !FlxG.sound.music.playing)
			FlxG.sound.music.play();
		FlxG.switchState(new MainMenuState());
	}

	inline function currentSampleRate():Int
	{
		return SAMPLE_RATES[sampleRateIndex];
	}

	function sampleRateLabel():String
	{
		return tr('midi_btn_rate') + ': ' + Std.int(currentSampleRate() / 1000) + 'k';
	}

	function gainLabel():String
	{
		return autoGainEnabled ? tr('midi_gain_auto') : tr('midi_gain_fixed');
	}

	// ------------------------------------------------------------ 音色库

	/** 音色库按钮文案：只表达“载入 / 卸载”，库名显示在右侧信息栏 */
	function bankLabel():String
	{
		return currentBank == null ? tr('midi_btn_bank_load') : tr('midi_btn_bank_unload');
	}

	/**
	 *  音色库显示名（右侧信息栏用）。
	 *
	 *  优先用库里的 INAM（现代库是 UTF-8，能正常显示中文/日文）；
	 *  解析器对非 UTF-8 编码（GBK 等）的字段会返回空串——按字节硬转只会在界面上
	 *  留一排豆腐块，这时改用文件名顶替。
	 */
	function bankNameLabel():String
	{
		if (currentBank == null)
			return tr('midi_bank_builtin');
		var name = clipText(currentBank.info.name, 16);
		if (name.length == 0)
			name = clipText(currentBankFileName, 16);
		if (name.length == 0)
			name = tr('midi_bank_unnamed');
		return name;
	}

	/** 没载入音色库就打开文件选择器；已载入则切回内置波形合成 */
	function toggleBank():Void
	{
		if (bankLoading)
			return;
		if (currentBank != null)
		{
			applyBank(null);
			currentBank = null;
			currentBankFileName = "";
			bankBtn.setText(bankLabel());
			status = tr('midi_status_bank_cleared');
			updateTextUI();
			return;
		}

		#if android
		// Android：系统选择器选不了 .sf2，改用内置扫描列表
		openSoundfontBrowser();
		return;
		#end

		bankLoading = true;
		status = tr('midi_status_bank_loading');
		updateTextUI();
		var opened = MidiFilePicker.pick(
			function(bytes:haxe.io.Bytes, name:String) loadBank(bytes, name),
			function()
			{
				bankLoading = false;
				status = tr('midi_status_cancelled');
				updateTextUI();
			},
			function()
			{
				bankLoading = false;
				status = tr('midi_status_read_failed');
				updateTextUI();
			},
			// Android 下 null = 所有文件（.sf2 没有标准 MIME）
			null,
			"*.sf2;*.sf3",
			".sf2,.sf3"
		);
		if (!opened)
		{
			bankLoading = false;
			updateTextUI();
		}
	}

	function loadBank(bytes:haxe.io.Bytes, name:String):Void
	{
		pendingBank = null;
		pendingBankError = null;
		pendingBankDone = false;
		pendingBankFileName = name;

		#if cpp
		// 大音色库解析要几秒，放到后台线程；结果用字段回传，主线程在 update 里取
		sys.thread.Thread.create(function()
		{
			var parsed:Sf2Bank = null;
			var error:String = null;
			try
			{
				parsed = Sf2Reader.parse(bytes);
			}
			catch (e:Dynamic)
			{
				error = Std.string(e);
			}
			pendingBank = parsed;
			pendingBankError = error;
			pendingBankDone = true;
		});
		#else
		try
		{
			pendingBank = Sf2Reader.parse(bytes);
		}
		catch (e:Dynamic)
		{
			pendingBankError = Std.string(e);
		}
		pendingBankDone = true;
		#end
	}

	function applyLoadedBank():Void
	{
		pendingBankDone = false;
		bankLoading = false;
		if (pendingBankError != null)
		{
			var msg = pendingBankError;
			pendingBankError = null;
			if (msg.length > 64)
				msg = msg.substr(0, 64);
			status = tr('midi_status_bank_failed', [msg]);
			updateTextUI();
			return;
		}

		currentBank = pendingBank;
		pendingBank = null;
		currentBankFileName = pendingBankFileName;
		pendingBankFileName = "";
		applyBank(currentBank);
		bankBtn.setText(bankLabel());
		status = tr('midi_status_bank_loaded');
		updateTextUI();
	}

	/** 把音色库套到当前播放器上，并从原来的位置重新开始（两套合成路径的状态不通用） */
	function applyBank(bank:Sf2Bank):Void
	{
		if (player == null)
			return;
		var pos = player.position;
		var wasPlaying = player.playing;
		player.bank = bank;
		player.seek(pos);
		if (wasPlaying)
			player.play();
		lastFinished = false;
	}

	function toggleGain():Void
	{
		autoGainEnabled = !autoGainEnabled;
		if (player != null)
			player.autoGain = autoGainEnabled;
		gainBtn.setText(gainLabel());
		status = tr('midi_status_gain_changed');
		updateTextUI();
	}

	/** 切换采样率：保存设置；若已载入 MIDI 则用新采样率重建，并从原时间继续播放 */
	function cycleSampleRate():Void
	{
		sampleRateIndex = (sampleRateIndex + 1) % SAMPLE_RATES.length;
		var rate = currentSampleRate();
		ClientPrefs.data.midiSampleRate = rate;
		ClientPrefs.saveSettings();
		sampleRateBtn.setText(sampleRateLabel());

		if (currentBytes != null)
		{
			var savedPos = player != null ? player.position : 0;
			var wasPlaying = player != null && player.playing;
			if (player != null)
			{
				player.dispose();
				player = null;
			}
			try
			{
				player = MidiStreamPlayer.fromBytes(currentBytes, rate, currentName);
				player.unlimitedVoices = unlimitedVoices;
				player.autoGain = autoGainEnabled;
				if (currentBank != null)
					player.bank = currentBank;
				player.seek(savedPos);
				if (wasPlaying)
					player.play();
				status = tr('midi_status_rate_changed');
			}
			catch (e:Dynamic)
			{
				status = tr('midi_status_load_failed', [Std.string(e).substr(0, 32)]);
			}
		}
		else
			status = tr('midi_status_rate_changed');
		lastFinished = false;
		updateTextUI();
	}

	/** unifont 下 CJK/全角字符占 2 个半角格，ASCII 占 1 格；按显示宽度补空格才能形成整齐的制表位 */
	function displayWidth(s:String):Int
	{
		var w = 0;
		for (i in 0...s.length)
		{
			var c = s.charCodeAt(i);
			var wide = (c >= 0x1100 && c <= 0x115F)   // Hangul Jamo
				|| (c >= 0x2E80 && c <= 0xA4CF)       // CJK 部件 / 统一汉字 / 注音
				|| (c >= 0xAC00 && c <= 0xD7A3)       // Hangul 音节
				|| (c >= 0xF900 && c <= 0xFAFF)       // CJK 兼容表意文字
				|| (c >= 0xFE30 && c <= 0xFE6F)       // CJK 兼容形式
				|| (c >= 0xFF00 && c <= 0xFF60)       // 全角 ASCII
				|| (c >= 0xFFE0 && c <= 0xFFE6);      // 全角符号
			w += wide ? 2 : 1;
		}
		return w;
	}

	/**
	 *  按显示宽度截断（CJK 记 2 格），超长时以 ... 收尾。
	 *  音色库名 / 文件名都可能很长，FlxText 会自动换行，直接塞进去会把版面撑坏。
	 */
	function clipText(s:String, maxCells:Int):String
	{
		if (s == null)
			return "";
		var start = 0;
		var end = s.length;
		while (start < end && s.charCodeAt(start) == 32)
			start++;
		while (end > start && s.charCodeAt(end - 1) == 32)
			end--;
		if (start > 0 || end < s.length)
			s = s.substring(start, end);
		if (displayWidth(s) <= maxCells)
			return s;

		var w = 0;
		var i = 0;
		while (i < s.length)
		{
			var cells = displayWidth(s.charAt(i));
			if (w + cells > maxCells - 3)
				break;
			w += cells;
			i++;
		}
		return s.substr(0, i) + '...';
	}

	/** 像 Word 制表位：把 label 补空格到固定 10 格，数值从同一列开始 */
	function pad(label:String, value:String):String
	{
		var s = label;
		var w = displayWidth(label);
		while (w < 10)
		{
			s += ' ';
			w++;
		}
		return s + value;
	}

	function updateTextUI():Void
	{
		statusText.text = tr('midi_label_status') + status;
		statusText.screenCenter(X);
		fileText.text = tr('midi_label_file') + clipText(player != null ? player.fileName : tr('midi_file_none'), 56);
		fileText.screenCenter(X);

		// 署名：用音色库时是 SpessaSynth 采样引擎；内置波形合成是 KathyEngine 自己的实现，
		// 两个分支都标出来，不再隐藏。
		var credit = (player != null && player.useSampler) ? 'Powered by SpessaSynth' : 'Powered by KathyEngine';
		if (poweredText.text != credit)
			poweredText.text = credit;
		// 每帧贴右下角：FlxText 的 width 要等下一次刷新才更新，直接用文本域实测尺寸定位，
		// 避免文案刚变化那一帧按旧宽度算坐标、把字顶出屏幕
		poweredText.x = FlxG.width - poweredText.textField.textWidth - 12;
		poweredText.y = FlxG.height - poweredText.textField.textHeight - 10;

		if (player != null)
		{
			if (dragging)
			{
				// 拖动中：左边是当前播放位置（仍在走），右边是松手后会跳到的位置
				var targetSec = dragProgress * player.duration;
				timeText.text = '${formatTime(player.position)} → ${formatTime(targetSec)} / ${formatTime(player.duration)}';
				timeText.color = 0xFF57F287;
			}
			else
			{
				var percent = Std.int(player.progress * 100);
				timeText.text = '${formatTime(player.position)} / ${formatTime(player.duration)}  ($percent%)';
				timeText.color = FlxColor.WHITE;
			}
			var limit = player.effectiveVoiceLimit;
			var limitLabel = (limit >= MidiSynth.MAX_VOICES) ? tr('midi_value_unlimited') : Std.string(limit);

			var beatInt = Std.int(player.beat);
			var totalBeatInt = Std.int(player.totalBeats);

			// 左侧：玩法 / 音符统计
			leftInfoText.text = [
				pad(tr('midi_col_nps'), Std.int(player.notesPerSecond) + ' ' + tr('midi_unit_s')),
				pad(tr('midi_col_notes'), player.playedNotes + ' / ' + player.totalNotes),
				pad(tr('midi_col_voices'), player.activeVoices + ' / ' + limitLabel),
				pad(tr('midi_col_beat'), beatInt + ' / ' + totalBeatInt),
				pad(tr('midi_col_bpm'), Std.string(Math.round(player.bpm))),
				pad(tr('midi_col_rate'), player.sampleRate + ' Hz')
			].join('\n');

			// 右侧：线程 / 渲染 / 元数据
			// 并行率：采样器模式用采样器的并行块占比，波形模式才用波形路径的计数，
			// 否则采样器模式下这一行永远是 0%，和上面的“采样 N”自相矛盾
			var par = player.useSampler
				? player.samplerParallelPercent
				: (player.renderCalls > 0 ? Std.int(player.parallelHits * 100 / player.renderCalls) : 0);
			// 采样器模式下“线程”显示的是采样声部的 worker 数；
			// 波形路径的 worker 在采样器模式下根本不工作，显示 0/32 会误导
			var workerValue:String;
			if (player.useSampler)
				workerValue = player.samplerWorkers > 0 ? tr('midi_unit_sampler') + ' ' + player.samplerWorkers + ' / ' + player.samplerParallelPercent + '%' : tr('midi_value_serial');
			else
				workerValue = player.activeWorkers + ' / ' + player.workerCount;
			rightInfoText.text = [
				pad(tr('midi_col_workers'), workerValue),
				pad(tr('midi_col_scope'), Std.string(MidiStream.SCOPE_SIZE)),
				pad(tr('midi_col_render'), Math.round(player.lastRenderMs * 10) / 10 + ' / ' + Math.round(player.avgRenderMs * 10) / 10 + ' ' + tr('midi_unit_ms')),
				pad(tr('midi_col_bank'), bankNameLabel()),
				pad(tr('midi_col_buffer'), player.bufferDepth + ' ' + tr('midi_unit_queued')),
				pad(tr('midi_col_parallel'), par + '%'),
				pad(tr('midi_col_peak_vox'), Std.string(player.peakVoices)),
				pad(tr('midi_col_released'), Std.string(player.releasedVoices)),
				pad(tr('midi_col_fmt_trk'), player.format + ' / ' + player.tracks),
				pad(tr('midi_col_div_evt'), player.division + ' / ' + player.eventCount),
				pad(tr('midi_col_fps'), Std.string(Std.int(measuredFps)))
			].join('\n');
		}
		else
		{
			timeText.text = '00:00 / 00:00  (0%)';
			timeText.color = FlxColor.WHITE;
			leftInfoText.text = pad(tr('midi_col_nps'), '0 ' + tr('midi_unit_s')) + '\n'
				+ pad(tr('midi_col_notes'), '0 / 0') + '\n'
				+ pad(tr('midi_col_voices'), '0') + '\n'
				+ pad(tr('midi_col_beat'), '0 / 0') + '\n'
				+ pad(tr('midi_col_bpm'), '120') + '\n'
				+ pad(tr('midi_col_rate'), '22050 Hz');
			rightInfoText.text = pad(tr('midi_col_workers'), '0 / 0') + '\n'
				+ pad(tr('midi_col_scope'), Std.string(MidiStream.SCOPE_SIZE)) + '\n'
				+ pad(tr('midi_col_fps'), Std.string(Std.int(measuredFps)));
		}
		timeText.screenCenter(X);
		// 左右面板垂直居中。按已知行数算而非依赖 text.height，
		// 因为 FlxText 的 autoHeight 在下一帧才重算，直接用 height 会慢一帧。
		var leftLines = 6; // NPS/NOTES/VOICES/BEAT/BPM/RATE
		var rightLines = (player != null) ? 11 : 3;
		leftInfoText.y = (FlxG.height - leftLines * 20) * 0.5;
		rightInfoText.y = (FlxG.height - rightLines * 20) * 0.5;
	}

	function updateProgressVisual(elapsed:Float):Void
	{
		// 拖动中：填充直接跟手并变白，音频仍在原位置继续播，松手才 seek
		if (dragging)
		{
			displayProgress = dragProgress;
			progressFill.color = 0xFFFFFFFF;
			progressFill.scale.x = dragProgress;
			progressHead.x = progressBg.x + dragProgress * BAR_W - 3;
			return;
		}
		progressFill.color = 0xFF57F287;

		var target = player != null ? player.progress : 0;
		if (target < 0) target = 0;
		if (target > 1) target = 1;

		// 指数平滑，帧率无关
		var k = 1 - Math.exp(-elapsed * 14);
		displayProgress += (target - displayProgress) * k;
		if (Math.abs(target - displayProgress) < 0.0005)
			displayProgress = target;

		progressFill.scale.x = displayProgress;
		progressHead.x = progressBg.x + displayProgress * BAR_W - 3;
	}

	function drawWave():Void
	{
		if (waveBitmap == null)
			return;

		waveBitmap.fillRect(waveBitmap.rect, 0x00000000);
		var mid:Int = Std.int(WAVE_H * 0.5);
		for (x in 0...WAVE_W)
			waveBitmap.setPixel32(x, mid, 0xFF333344);

		if (player == null)
		{
			waveSprite.dirty = true;
			return;
		}

		var stream = player.stream;
		var n = stream.scopeLength;
		if (n <= 0)
		{
			waveSprite.dirty = true;
			return;
		}

		// 按像素列反向取样，保证每个 x 都有数据，避免 512→600 映射跳列形成梳齿
		for (x in 0...WAVE_W)
		{
			var index = Std.int(x * n / WAVE_W);
			if (index >= n)
				index = n - 1;
			var value = stream.getScope(index);
			var y = Std.int(mid - value * mid * 0.9);
			y = Std.int(FlxMath.bound(y, 0, WAVE_H - 1));
			var from = Std.int(Math.min(y, mid));
			var to = Std.int(Math.max(y, mid));
			for (yy in from...to + 1)
				waveBitmap.setPixel32(x, yy, 0xFF57F287);
		}
		waveSprite.dirty = true;
	}

	static function formatTime(seconds:Float):String
	{
		var total = Std.int(Math.max(0, seconds));
		var mins = Std.int(total / 60);
		var secs = total % 60;
		return mins + ':' + (secs < 10 ? '0' : '') + secs;
	}

	override function destroy():Void
	{
		if (player != null)
		{
			player.dispose();
			player = null;
		}
		currentBank = null;
		pendingBank = null;
		super.destroy();
	}

	#if android
	// ---------------------------------------------------------- 内置音色库浏览器

	/** 扫描常见目录里的 .sf2 / .sf3，弹出内置列表 */
	function openSoundfontBrowser():Void
	{
		browseFiles = scanSoundfonts();
		browsePage = 0;
		if (!browseOpen)
			buildSoundfontBrowser();
		browseOpen = true;
		browseBackdrop.visible = true;
		browseTitle.visible = true;
		for (r in browseRows)
			setBrowseVisible(r, true);
		setBrowseVisible(browsePrev, true);
		setBrowseVisible(browseNext, true);
		setBrowseVisible(browseClose, true);
		refreshSoundfontBrowser();
	}

	function buildSoundfontBrowser():Void
	{
		// 遮罩：既压暗背景，也挡住下面的按钮，避免点列表时误触别的操作
		browseBackdrop = new FlxSprite(0, 0).makeGraphic(FlxG.width, FlxG.height, 0xFF101018);
		browseBackdrop.alpha = 0.93;
		browseBackdrop.scrollFactor.set();
		add(browseBackdrop);

		browseTitle = new FlxText(0, 92, FlxG.width, '', 20);
		browseTitle.setFormat(fontPath(), 20, 0xFFFFFFFF, CENTER, FlxTextBorderStyle.NONE);
		browseTitle.scrollFactor.set();
		add(browseTitle);

		var rowW = 760;
		var rowX = Std.int((FlxG.width - rowW) * 0.5);
		var y = 146;
		for (i in 0...BROWSE_ROWS)
		{
			// 初始标签必须非空：FlxText 用空串创建时帧高度是 0，之后再 setText 也不会重新撑开，
			// 表现为行条有底但没有文字
			var b = new MidiButton(this, rowX, y, rowW, 40, ' ', fontPath());
			browseRows.push(b);
			y += 46;
		}
		var pageY = y + 12;
		browsePrev = new MidiButton(this, rowX, pageY, 200, 40, tr('midi_browse_prev'), fontPath());
		browseClose = new MidiButton(this, rowX + Std.int((rowW - 200) * 0.5), pageY, 200, 40, tr('midi_browse_close'), fontPath());
		browseNext = new MidiButton(this, rowX + rowW - 200, pageY, 200, 40, tr('midi_browse_next'), fontPath());
	}

	function refreshSoundfontBrowser():Void
	{
		var pages = Std.int((browseFiles.length + BROWSE_ROWS - 1) / BROWSE_ROWS);
		if (pages < 1)
			pages = 1;
		if (browsePage >= pages)
			browsePage = pages - 1;

		for (i in 0...browseRows.length)
		{
			var idx = browsePage * BROWSE_ROWS + i;
			var row = browseRows[i];
			if (idx < browseFiles.length)
			{
				var path = browseFiles[idx];
				row.enabled = true;
				row.setLabel(path.substr(path.lastIndexOf('/') + 1));
			}
			else
			{
				// 空槽位：真的一个都没扫到时给提示，否则留白
				row.enabled = false;
				row.setLabel(browseFiles.length == 0 && i == 0 ? tr('midi_browse_empty') : '');
			}
		}
		browsePrev.enabled = browsePage > 0;
		browseNext.enabled = browsePage < pages - 1;
		browseTitle.text = tr('midi_browse_title') + '   ' + (browsePage + 1) + ' / ' + pages + '   (' + browseFiles.length + ')';
	}

	function updateSoundfontBrowser():Void
	{
		for (r in browseRows)
			r.syncVisual();
		browsePrev.syncVisual();
		browseNext.syncVisual();
		browseClose.syncVisual();

		for (i in 0...browseRows.length)
		{
			if (browseRows[i].hit())
			{
				var idx = browsePage * BROWSE_ROWS + i;
				if (idx < browseFiles.length)
					loadScannedBank(browseFiles[idx]);
				return;
			}
		}
		if (browsePrev.hit())
		{
			browsePage--;
			refreshSoundfontBrowser();
			return;
		}
		if (browseNext.hit())
		{
			browsePage++;
			refreshSoundfontBrowser();
			return;
		}
		if (browseClose.hit())
			closeSoundfontBrowser();
	}

	function closeSoundfontBrowser():Void
	{
		browseOpen = false;
		browseBackdrop.visible = false;
		browseTitle.visible = false;
		for (r in browseRows)
			setBrowseVisible(r, false);
		setBrowseVisible(browsePrev, false);
		setBrowseVisible(browseNext, false);
		setBrowseVisible(browseClose, false);
	}

	inline function setBrowseVisible(b:MidiButton, v:Bool):Void
	{
		// 必须连描边一起处理：关闭时若鼠标/手指正好停在某一行上，
		// 绿色描边会留在屏幕上（界面「滞留」的来源）
		b.show(v);
	}

	/** 按完整路径读文件并解析（native 读，不经过 Java 字节数组，大音色库不容易 OOM） */
	function loadScannedBank(path:String):Void
	{
		closeSoundfontBrowser();
		var name = path.substr(path.lastIndexOf('/') + 1);
		try
		{
			var bytes = sys.io.File.getBytes(path);
			bankLoading = true;
			status = tr('midi_status_bank_loading');
			updateTextUI();
			loadBank(bytes, name);
		}
		catch (e:Dynamic)
		{
			bankLoading = false;
			status = tr('midi_status_read_failed');
			updateTextUI();
		}
	}

	function scanSoundfonts():Array<String>
	{
		var roots:Array<String> = [];
		var depths:Array<Int> = [];

		// 先看游戏自己的目录：按移动端存储设置解析出来的数据根目录（mods / saves 那一层），
		// 以及应用私有外部目录；用户把音色库丢进去也能直接列出来
		for (dir in [StorageUtil.getExternalStorageDirectory(), StorageUtil.getStorageDirectory()])
		{
			if (dir == null || dir.length < 2)
				continue;
			if (dir.charAt(dir.length - 1) == '/')
				dir = dir.substr(0, dir.length - 1);
			if (!roots.contains(dir))
			{
				roots.push(dir);
				depths.push(2);
			}
		}
		for (i in 0...SCAN_ROOTS.length)
		{
			roots.push(SCAN_ROOTS[i]);
			depths.push(SCAN_DEPTHS[i]);
		}

		var found:Array<String> = [];
		for (i in 0...roots.length)
			collectSoundfonts(roots[i], 0, depths[i], found);

		var seen = new Map<String, Bool>();
		var out:Array<String> = [];
		for (p in found)
		{
			if (seen.exists(p))
				continue;
			seen[p] = true;
			out.push(p);
		}
		out.sort(function(a, b)
		{
			var la = a.toLowerCase();
			var lb = b.toLowerCase();
			return la < lb ? -1 : (la > lb ? 1 : 0);
		});
		return out;
	}

	/** 只收 .sf2 / .sf3；无权限或不存在目录直接跳过，不打断整体扫描 */
	function collectSoundfonts(dir:String, depth:Int, maxDepth:Int, out:Array<String>):Void
	{
		if (out.length >= 200 || depth > maxDepth)
			return;
		var entries:Array<String> = null;
		try
		{
			if (!sys.FileSystem.exists(dir) || !sys.FileSystem.isDirectory(dir))
				return;
			entries = sys.FileSystem.readDirectory(dir);
		}
		catch (e:Dynamic)
		{
			return;
		}
		if (entries == null)
			return;
		for (name in entries)
		{
			var path = dir + '/' + name;
			var isDir = false;
			try
			{
				isDir = sys.FileSystem.isDirectory(path);
			}
			catch (e:Dynamic) {}
			if (isDir)
			{
				collectSoundfonts(path, depth + 1, maxDepth, out);
				continue;
			}
			var lower = name.toLowerCase();
			if (lower.endsWith('.sf2') || lower.endsWith('.sf3'))
				out.push(path);
		}
	}
	#end
}

/**
 *  播放器按钮：纯色块 + 2px 描边 + 居中文字。
 *
 *  界面用的是点阵字体，圆角、渐变、阴影都会糊成一片，所以状态只用纯色区分：
 *  普通 / 悬停（提亮 + 绿色描边）/ 按下（压暗）/ 禁用（更暗 + 灰字）。
 *  贴图只建一次白色，之后靠 color 染色，避免每次变色都重新分配 BitmapData。
 */
private class MidiButton
{
	static inline var COLOR_NORMAL = 0xFF333344;
	static inline var COLOR_HOVER = 0xFF44445C;
	static inline var COLOR_PRESSED = 0xFF2A2A38;
	static inline var COLOR_DISABLED = 0xFF26262E;
	static inline var COLOR_ACCENT = 0xFF57F287;
	static inline var COLOR_TEXT = 0xFFFFFFFF;
	static inline var COLOR_TEXT_OFF = 0xFF6A6A72;

	static inline var STATE_NORMAL = 0;
	static inline var STATE_HOVER = 1;
	static inline var STATE_PRESSED = 2;
	static inline var STATE_DISABLED = 3;

	public var bg(default, null):FlxSprite;
	public var text(default, null):FlxText;

	var border:FlxSprite;
	var state:Int = -1;
	/** 创建它的 State，重建标签精灵时要用 */
	var host:flixel.FlxState;
	/** 字体名，重建标签时沿用 */
	var labelFont:String;

	public var enabled(default, set):Bool = true;

	public function new(target:flixel.FlxState, x:Float, y:Float, width:Int, height:Int, label:String, font:String)
	{
		host = target;
		labelFont = font;
		border = new FlxSprite(x - 2, y - 2).makeGraphic(width + 4, height + 4, 0xFFFFFFFF);
		border.color = COLOR_ACCENT;
		border.scrollFactor.set();
		border.visible = false;
		target.add(border);

		bg = new FlxSprite(x, y).makeGraphic(width, height, 0xFFFFFFFF);
		bg.color = COLOR_NORMAL;
		bg.scrollFactor.set();
		target.add(bg);

		text = new FlxText(x, y + (height - 20) * 0.5, width, label, 16);
		text.setFormat(font, 16, COLOR_TEXT, CENTER, FlxTextBorderStyle.NONE);
		text.scrollFactor.set();
		target.add(text);
	}

	public function setText(value:String):Void
	{
		text.text = value;
	}

	/**
	 *  重建标签（销毁旧 FlxText 再新建）。
	 *
	 *  直接改 text.text 在部分平台会把旧帧尺寸留下来，文字被压成细条或干脆不显示；
	 *  更麻烦的是——隐藏过的 FlxText 再显示时也不再出画（第二次打开列表时，
	 *  内容没变的行就是空的）。所以这里无条件重建，不复用旧精灵。
	 */
	public function setLabel(value:String):Void
	{
		host.remove(text, true);
		text = new FlxText(bg.x, bg.y + (bg.height - 20) * 0.5, Std.int(bg.width), value, 16);
		text.setFormat(labelFont, 16, enabled ? COLOR_TEXT : COLOR_TEXT_OFF, CENTER, FlxTextBorderStyle.NONE);
		text.scrollFactor.set();
		host.add(text);
	}

	/** 整组显示/隐藏（含描边与状态复位），用于临时面板的开关 */
	public function show(v:Bool):Void
	{
		if (!v)
			state = -1;
		border.visible = v && (state == STATE_HOVER || state == STATE_PRESSED);
		bg.visible = v;
		if (text != null)
			text.visible = v;
	}

	/** 是否被点击（禁用时永远不触发） */
	public function hit():Bool
	{
		if (!enabled)
			return false;
		#if desktop
		return FlxG.mouse.justPressed && FlxG.mouse.overlaps(bg, FlxG.camera);
		#else
		return TouchUtil.justPressed && TouchUtil.overlaps(bg, FlxG.camera);
		#end
	}

	/** 每帧调用：刷新悬停 / 按下状态，状态没变时不重绘 */
	public function syncVisual():Void
	{
		var s = STATE_NORMAL;
		if (!enabled)
		{
			s = STATE_DISABLED;
		}
		else
		{
			#if desktop
			if (FlxG.mouse.overlaps(bg, FlxG.camera))
				s = FlxG.mouse.pressed ? STATE_PRESSED : STATE_HOVER;
			#else
			if ((TouchUtil.pressed || TouchUtil.justPressed) && TouchUtil.overlaps(bg, FlxG.camera))
				s = STATE_PRESSED;
			#end
		}
		if (s == state)
			return;
		state = s;
		border.visible = s == STATE_HOVER || s == STATE_PRESSED;
		bg.color = switch (s)
		{
			case STATE_HOVER: COLOR_HOVER;
			case STATE_PRESSED: COLOR_PRESSED;
			case STATE_DISABLED: COLOR_DISABLED;
			default: COLOR_NORMAL;
		};
		text.color = enabled ? COLOR_TEXT : COLOR_TEXT_OFF;
	}

	function set_enabled(value:Bool):Bool
	{
		if (enabled == value)
			return value;
		enabled = value;
		state = -1;
		return value;
	}
}



package states;

import backend.MusicBeatState;
import backend.Paths;
import backend.Language;
import backend.ClientPrefs;
import backend.midi.MidiFilePicker;
import backend.midi.MidiStream;
import backend.midi.MidiStreamPlayer;
import backend.midi.MidiSynth;
import backend.soundfont.Sf2Bank;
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

	var progressBg:FlxSprite;
	var progressFill:FlxSprite;
	var progressHead:FlxSprite;
	var displayProgress:Float = 0;
	var measuredFps:Float = 0;

	var waveSprite:FlxSprite;
	var waveBitmap:BitmapData;
	var waveTick:Int = 0;

	var openBtnBg:FlxSprite;
	var openBtnText:FlxText;
	var stopBtnBg:FlxSprite;
	var stopBtnText:FlxText;
	var backBtnBg:FlxSprite;
	var backBtnText:FlxText;
	var voiceModeBtnBg:FlxSprite;
	var voiceModeBtnText:FlxText;
	var sampleRateBtnBg:FlxSprite;
	var sampleRateBtnText:FlxText;
	var gainBtnBg:FlxSprite;
	var gainBtnText:FlxText;
	var bankBtnBg:FlxSprite;
	var bankBtnText:FlxText;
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

		progressFill = new FlxSprite(progressBg.x, progressBg.y).makeGraphic(BAR_W, 18, 0xFF57F287);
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

		var buttonY:Float = 410;
		openBtnBg = makeButton(FlxG.width * 0.5 - 260, buttonY, 160, tr('midi_btn_open'));
		stopBtnBg = makeButton(FlxG.width * 0.5 - 80, buttonY, 160, tr('midi_btn_stop'));
		backBtnBg = makeButton(FlxG.width * 0.5 + 100, buttonY, 160, tr('midi_btn_back'));
		openBtnText = makeButtonLabel(openBtnBg, tr('midi_btn_open'));
		stopBtnText = makeButtonLabel(stopBtnBg, tr('midi_btn_stop'));
		backBtnText = makeButtonLabel(backBtnBg, tr('midi_btn_back'));

		voiceModeBtnBg = makeButton(FlxG.width * 0.5 - 110, 375, 220, tr('midi_voices_auto'));
		voiceModeBtnText = makeButtonLabel(voiceModeBtnBg, tr('midi_voices_auto'));

		// 采样率按钮：从存档恢复档位（找不到时默认 48000）
		var savedRate = ClientPrefs.data.midiSampleRate;
		sampleRateIndex = SAMPLE_RATES.indexOf(savedRate);
		if (sampleRateIndex < 0)
			sampleRateIndex = 2;
		sampleRateBtnBg = makeButton(FlxG.width * 0.5 - 290, 375, 160, tr('midi_btn_rate'));
		sampleRateBtnText = makeButtonLabel(sampleRateBtnBg, sampleRateLabel());

		// 增益模式按钮：默认固定增益（高 NPS 响度稳定），可切到自动衰减
		gainBtnBg = makeButton(FlxG.width * 0.5 + 130, 375, 150, gainLabel());
		gainBtnText = makeButtonLabel(gainBtnBg, gainLabel());

		// 音色库按钮：未载入时打开 .sf2 选择器，已载入时切回内置合成
		bankBtnBg = makeButton(FlxG.width * 0.5 + 270, buttonY, 170, bankLabel());
		bankBtnText = makeButtonLabel(bankBtnBg, bankLabel());

		hintText = new FlxText(0, FlxG.height - 48, 0, tr('midi_hint'), 16);
		hintText.setFormat(fontPath(), 16, 0xFF666666, CENTER, FlxTextBorderStyle.NONE);
		hintText.screenCenter(X);
		hintText.scrollFactor.set();
		add(hintText);

		updateTextUI();
		drawWave();
	}

	function makeButton(x:Float, y:Float, width:Int, label:String):FlxSprite
	{
		var bg = new FlxSprite(x, y).makeGraphic(width, 42, 0xFF333344);
		bg.scrollFactor.set();
		add(bg);
		return bg;
	}

	function makeButtonLabel(bg:FlxSprite, label:String):FlxText
	{
		var text = new FlxText(bg.x, bg.y + 11, Std.int(bg.width), label, 16);
		text.setFormat(fontPath(), 16, FlxColor.WHITE, CENTER, FlxTextBorderStyle.NONE);
		text.scrollFactor.set();
		add(text);
		return text;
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

		if (player != null)
		{
			#if desktop
			if (FlxG.mouse.justPressed && FlxG.mouse.overlaps(progressBg, FlxG.camera))
				seekFromPointer(FlxG.mouse.x);
			if (controls.UI_LEFT_P)
				seekBy(-5);
			if (controls.UI_RIGHT_P)
				seekBy(5);
			#else
			if (TouchUtil.justPressed && TouchUtil.overlaps(progressBg, FlxG.camera))
				seekFromPointer(TouchUtil.touch.x);
			#end
		}

		if (controls.BACK)
		{
			goBack();
			return;
		}

		if (controls.ACCEPT || buttonHit(openBtnBg))
		{
			openFile();
			return;
		}

		#if desktop
		if (FlxG.keys.justPressed.SPACE || buttonHit(stopBtnBg))
		#else
		if (buttonHit(stopBtnBg))
		#end
		{
			stopPlayback();
		}

		#if desktop
		if (FlxG.keys.justPressed.V || buttonHit(voiceModeBtnBg))
		#else
		if (buttonHit(voiceModeBtnBg))
		#end
		{
			toggleVoiceMode();
		}

		#if desktop
		if (FlxG.keys.justPressed.R || buttonHit(sampleRateBtnBg))
		#else
		if (buttonHit(sampleRateBtnBg))
		#end
		{
			cycleSampleRate();
		}

		#if desktop
		if (FlxG.keys.justPressed.G || buttonHit(gainBtnBg))
		#else
		if (buttonHit(gainBtnBg))
		#end
		{
			toggleGain();
		}

		if (buttonHit(backBtnBg))
			goBack();

		#if desktop
		if (FlxG.keys.justPressed.B || buttonHit(bankBtnBg))
		#else
		if (buttonHit(bankBtnBg))
		#end
		{
			toggleBank();
		}
	}

	function toggleVoiceMode():Void
	{
		unlimitedVoices = !unlimitedVoices;
		if (player != null)
			player.unlimitedVoices = unlimitedVoices;
			player.autoGain = autoGainEnabled;
		voiceModeBtnText.text = unlimitedVoices ? tr('midi_voices_unlimited') : tr('midi_voices_auto');
		updateTextUI();
	}

	function buttonHit(bg:FlxSprite):Bool
	{
		if (bg == null)
			return false;
		#if desktop
		return FlxG.mouse.justPressed && FlxG.mouse.overlaps(bg, FlxG.camera);
		#else
		return TouchUtil.justPressed && TouchUtil.overlaps(bg, FlxG.camera);
		#end
	}

	function seekFromPointer(x:Float):Void
	{
		if (player == null)
			return;
		var ratio = (x - progressBg.x) / BAR_W;
		ratio = FlxMath.bound(ratio, 0, 1);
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

	function seekBy(seconds:Float):Void
	{
		if (player == null)
			return;
		try
		{
			player.seek(player.position + seconds);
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
			}
		);
	}

	function stopPlayback():Void
	{
		if (player == null)
			return;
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

	/**
	 *  音色库显示名。
	 *
	 *  优先用库里的 INAM（现代库是 UTF-8，能正常显示中文/日文）；
	 *  解析器对非 UTF-8 编码（GBK 等）的字段会返回空串——按字节硬转只会在界面上
	 *  留一排豆腐块，这时改用文件名顶替。
	 */
	function bankLabel():String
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
			bankBtnText.text = bankLabel();
			status = tr('midi_status_bank_cleared');
			updateTextUI();
			return;
		}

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
		bankBtnText.text = bankLabel();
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
		gainBtnText.text = gainLabel();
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
		sampleRateBtnText.text = sampleRateLabel();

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

		if (player != null)
		{
			var percent = Std.int(player.progress * 100);
			timeText.text = '${formatTime(player.position)} / ${formatTime(player.duration)}  ($percent%)';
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
			var par = player.renderCalls > 0 ? Std.int(player.parallelHits * 100 / player.renderCalls) : 0;
			rightInfoText.text = [
				pad(tr('midi_col_workers'), player.activeWorkers + ' / ' + player.workerCount),
				pad(tr('midi_col_scope'), Std.string(MidiStream.SCOPE_SIZE)),
				pad(tr('midi_col_render'), Math.round(player.lastRenderMs * 10) / 10 + ' / ' + Math.round(player.avgRenderMs * 10) / 10 + ' ' + tr('midi_unit_ms')),
				pad(tr('midi_col_bank'), player.useSampler ? bankLabel() : tr('midi_bank_builtin')),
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
}

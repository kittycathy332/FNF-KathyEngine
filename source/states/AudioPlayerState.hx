package states;

import backend.MusicBeatState;
import backend.Paths;
import backend.audio.AudioTrack;
import backend.midi.MidiFilePicker;
import flixel.FlxG;
import flixel.FlxSprite;
import flixel.math.FlxMath;
import flixel.text.FlxText;
import flixel.util.FlxColor;
import mobile.backend.TouchUtil;
import openfl.display.BitmapData;

/**
 *  独立的通用音频播放器界面（非 SubState）。
 *
 *  支持 MP3 / OGG / WAV / FLAC，解码走 backend.audio.AudioTrack，
 *  与游戏内 PlayState / Paths 的音频缓存完全隔离，不影响三方模组。
 *
 *  所有文案固定英文，不进多语言系统，也不修改任何语言包。
 */
class AudioPlayerState extends MusicBeatState
{
	static inline var BAR_W:Int = 600;
	static inline var BTN_W:Int = 150;
	static inline var BTN_H:Int = 42;
	static inline var BTN_GAP:Int = 12;
	static inline var BTN_ROW1_Y:Int = 356;
	static inline var BTN_ROW2_Y:Int = BTN_ROW1_Y + BTN_H + 14;

	static inline var WAVE_W:Int = 600;
	static inline var WAVE_H:Int = 96;

	static inline var COLOR_NORMAL:Int = 0xFF333344;
	static inline var COLOR_HOVER:Int = 0xFF44445C;
	static inline var COLOR_PRESSED:Int = 0xFF2A2A38;
	static inline var COLOR_DISABLED:Int = 0xFF26262E;
	static inline var COLOR_ACCENT:Int = 0xFF57F287;
	static inline var COLOR_TEXT:Int = 0xFFFFFFFF;

	var uiFont:String = null;

	inline function fontPath():String
	{
		if (uiFont == null)
			uiFont = 'unifont-18.0.01.otf';
		return Paths.font(uiFont);
	}

	var track:AudioTrack = null;
	var status:String = 'No file loaded. Click OPEN to choose an audio file.';
	var lastFinished:Bool = false;

	var titleText:FlxText;
	var statusText:FlxText;
	var fileText:FlxText;
	var timeText:FlxText;
	var hintText:FlxText;
	var levelLeft:FlxSprite;
	var levelRight:FlxSprite;

	var progressBg:FlxSprite;
	var progressFill:FlxSprite;
	var progressHead:FlxSprite;
	var displayProgress:Float = 0;
	var dragging:Bool = false;
	var dragProgress:Float = 0;

	var waveSprite:FlxSprite;
	var waveBitmap:BitmapData;
	var waveTick:Int = 0;

	var openBtn:AudioButton;
	var playBtn:AudioButton;
	var stopBtn:AudioButton;
	var volDownBtn:AudioButton;
	var volUpBtn:AudioButton;
	var backBtn:AudioButton;
	var seekBackBtn:AudioButton;
	var seekFwdBtn:AudioButton;
	var loopBtn:AudioButton;

	var looping:Bool = false;
	var volume:Float = 0.8;

	override function create():Void
	{
		super.create();

		// 与主菜单共用的 music 对象在这里只停不销毁：destroy 会让全局 FlxG.sound 失效
		if (FlxG.sound.music != null)
			FlxG.sound.music.stop();

		var bg = new FlxSprite().makeGraphic(FlxG.width, FlxG.height, 0xFF101018);
		bg.scrollFactor.set();
		add(bg);

		titleText = new FlxText(0, 28, 0, 'Audio Player', 32);
		titleText.setFormat(fontPath(), 32, FlxColor.WHITE, CENTER, FlxTextBorderStyle.NONE);
		titleText.screenCenter(X);
		titleText.scrollFactor.set();
		add(titleText);

		statusText = new FlxText(0, 78, FlxG.width, status, 16);
		statusText.setFormat(fontPath(), 16, COLOR_ACCENT, CENTER, FlxTextBorderStyle.NONE);
		statusText.scrollFactor.set();
		add(statusText);

		fileText = new FlxText(0, 106, FlxG.width, '', 16);
		fileText.setFormat(fontPath(), 16, 0xFFBBBBBB, CENTER, FlxTextBorderStyle.NONE);
		fileText.scrollFactor.set();
		add(fileText);

		progressBg = new FlxSprite(0, 142).makeGraphic(BAR_W, 18, 0xFF222233);
		progressBg.scrollFactor.set();
		progressBg.screenCenter(X);
		add(progressBg);

		progressFill = new FlxSprite(progressBg.x, progressBg.y).makeGraphic(BAR_W, 18, 0xFFFFFFFF);
		progressFill.color = COLOR_ACCENT;
		progressFill.origin.x = 0;
		progressFill.scale.x = 0;
		progressFill.scrollFactor.set();
		add(progressFill);

		progressHead = new FlxSprite(progressBg.x, progressBg.y).makeGraphic(6, 18, 0xFFFFFFFF);
		progressHead.scrollFactor.set();
		add(progressHead);

		timeText = new FlxText(0, 168, 0, '', 16);
		timeText.setFormat(fontPath(), 16, FlxColor.WHITE, CENTER, FlxTextBorderStyle.NONE);
		timeText.screenCenter(X);
		timeText.scrollFactor.set();
		add(timeText);

		waveBitmap = new BitmapData(WAVE_W, WAVE_H, true, 0x00000000);
		waveSprite = new FlxSprite(0, 200);
		waveSprite.pixels = waveBitmap;
		waveSprite.screenCenter(X);
		waveSprite.scrollFactor.set();
		add(waveSprite);

		levelLeft = new FlxSprite(0, 0).makeGraphic(8, 1, COLOR_ACCENT);
		levelRight = new FlxSprite(0, 0).makeGraphic(8, 1, COLOR_ACCENT);
		levelLeft.origin.set(0, 1);
		levelRight.origin.set(0, 1);
		levelLeft.scrollFactor.set();
		levelRight.scrollFactor.set();
		add(levelLeft);
		add(levelRight);

		// 第一行：打开 / 播放 / 停止 / 后退5s / 前进5s / 返回
		// 第二行：音量- / 音量+ / 循环
		var cols:Int = 6;
		var gridW:Int = BTN_W * cols + BTN_GAP * (cols - 1);
		var gridX:Float = (FlxG.width - gridW) * 0.5;
		var col:Int = BTN_W + BTN_GAP;

		openBtn = new AudioButton(this, gridX, BTN_ROW1_Y, BTN_W, BTN_H, 'OPEN', fontPath());
		playBtn = new AudioButton(this, gridX + col, BTN_ROW1_Y, BTN_W, BTN_H, 'PLAY', fontPath());
		stopBtn = new AudioButton(this, gridX + col * 2, BTN_ROW1_Y, BTN_W, BTN_H, 'STOP', fontPath());
		seekBackBtn = new AudioButton(this, gridX + col * 3, BTN_ROW1_Y, BTN_W, BTN_H, '-5 SEC', fontPath());
		seekFwdBtn = new AudioButton(this, gridX + col * 4, BTN_ROW1_Y, BTN_W, BTN_H, '+5 SEC', fontPath());
		backBtn = new AudioButton(this, gridX + col * 5, BTN_ROW1_Y, BTN_W, BTN_H, 'BACK', fontPath());

		volDownBtn = new AudioButton(this, gridX + col, BTN_ROW2_Y, BTN_W, BTN_H, 'VOL -', fontPath());
		volUpBtn = new AudioButton(this, gridX + col * 2, BTN_ROW2_Y, BTN_W, BTN_H, 'VOL +', fontPath());
		loopBtn = new AudioButton(this, gridX + col * 3, BTN_ROW2_Y, BTN_W, BTN_H, 'LOOP: OFF', fontPath());

		hintText = new FlxText(0, FlxG.height - 48, FlxG.width, 'Formats: MP3 / OGG / WAV / FLAC   |   SPACE = Play/Pause   |   Click progress bar to seek', 16);
		hintText.setFormat(fontPath(), 16, 0xFF666666, CENTER, FlxTextBorderStyle.NONE);
		hintText.scrollFactor.set();
		add(hintText);

		updateTextUI();
		drawWave();
	}

	override function update(elapsed:Float):Void
	{
		super.update(elapsed);

		updateProgressVisual(elapsed);
		updateTextUI();

		if (track != null)
		{
			if (!track.playing && !lastFinished && track.position >= track.duration - 1 && track.duration > 0)
			{
				status = 'Finished';
				lastFinished = true;
			}
			if (++waveTick % 2 == 0)
				drawWave();
		}

		// 进度条：拖动中只更新显示，松手才真正 seek
		if (track != null)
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

		#if desktop
		if (FlxG.keys.justPressed.SPACE || playBtn.hit())
		#else
		if (playBtn.hit())
		#end
			togglePlay();

		if (stopBtn.hit())
			stopPlayback();
		if (seekBackBtn.hit())
			seekBy(-5000);
		if (seekFwdBtn.hit())
			seekBy(5000);
		if (volDownBtn.hit())
			changeVolume(-0.1);
		if (volUpBtn.hit())
			changeVolume(0.1);
		if (loopBtn.hit())
			toggleLoop();
		if (backBtn.hit())
			goBack();

		refreshButtons();
	}

	function updateProgressVisual(elapsed:Float):Void
	{
		var target:Float = 0;
		if (track != null && track.duration > 0)
			target = FlxMath.bound(track.position / track.duration, 0, 1);
		if (dragging)
			target = dragProgress;

		if (Math.abs(target - displayProgress) > 0.0005)
			displayProgress = FlxMath.lerp(displayProgress, target, Math.min(1, elapsed * 18));
		else
			displayProgress = target;

		progressFill.scale.x = BAR_W * displayProgress;
		progressHead.x = progressBg.x + BAR_W * displayProgress - 3;

		// 电平表：直接读 OpenFL SoundChannel 的左右 peak，无频谱依赖
		var l:Float = (track == null) ? 0 : track.peakLeft;
		var r:Float = (track == null) ? 0 : track.peakRight;
		var maxH:Float = WAVE_H;
		levelLeft.setGraphicSize(8, Std.int(maxH * l));
		levelRight.setGraphicSize(8, Std.int(maxH * r));
		levelLeft.updateHitbox();
		levelRight.updateHitbox();
		levelLeft.setPosition(progressBg.x - 18, progressBg.y + 18 + maxH - levelLeft.height);
		levelRight.setPosition(progressBg.x + BAR_W + 10, progressBg.y + 18 + maxH - levelRight.height);
	}

	function updateTextUI():Void
	{
		statusText.text = status;
		if (track == null)
		{
			fileText.text = '';
			timeText.text = '00:00 / 00:00';
			return;
		}
		fileText.text = track.name + '  [' + track.format.toUpperCase() + ']';
		timeText.text = formatTime(track.position) + ' / ' + formatTime(track.duration)
			+ '   |   Volume ' + Std.int(volume * 100) + '%';
	}

	static function formatTime(ms:Float):String
	{
		if (ms < 0) ms = 0;
		var total:Int = Std.int(ms / 1000);
		var m:Int = Std.int(total / 60);
		var s:Int = total % 60;
		return (m < 10 ? '0' : '') + m + ':' + (s < 10 ? '0' : '') + s;
	}

	function pointerRatio(x:Float):Float
	{
		return FlxMath.bound((x - progressBg.x) / BAR_W, 0, 1);
	}

	function commitSeek(ratio:Float):Void
	{
		if (track == null)
			return;
		track.position = ratio * track.duration;
		displayProgress = ratio;
		lastFinished = false;
		status = track.playing ? 'Playing' : 'Paused';
	}

	function seekBy(deltaMs:Float):Void
	{
		if (track == null)
			return;
		track.position = track.position + deltaMs;
		lastFinished = false;
	}

	function changeVolume(delta:Float):Void
	{
		volume = FlxMath.bound(volume + delta, 0, 1);
		if (track != null)
			track.volume = volume;
	}

	function toggleLoop():Void
	{
		looping = !looping;
		if (track != null)
			track.loop = looping;
		loopBtn.setText('LOOP: ' + (looping ? 'ON' : 'OFF'));
	}

	function openFile():Void
	{
		if (track != null)
		{
			track.destroy();
			track = null;
		}
		lastFinished = false;
		displayProgress = 0;
		status = 'Choosing file...';
		updateTextUI();

		#if android
		// Android：走无 16MB 上限的缓存复制路径，解码器从本地文件直接读。
		MidiFilePicker.pickAudio(
			function(path:String, name:String)
			{
				loadFromPath(path, name);
			},
			function()
			{
				status = 'File dialog canceled.';
				updateTextUI();
			},
			function(reason:String)
			{
				status = 'Could not read file: ' + (reason != null ? reason : 'unknown error');
				updateTextUI();
			},
			'audio/*'
		);
		#else
		MidiFilePicker.pick(
			function(bytes:haxe.io.Bytes, name:String)
			{
				try
				{
					var t:AudioTrack = AudioTrack.load(bytes, name);
					if (t == null)
					{
						status = 'Failed: ' + AudioTrack.lastError;
						track = null;
					}
					else
					{
						track = t;
						track.volume = volume;
						track.loop = looping;
						status = 'Loaded. Press PLAY.';
						lastFinished = false;
						displayProgress = 0;
					}
				}
				catch (e:Dynamic)
				{
					track = null;
					status = 'Failed: ' + Std.string(e);
				}
				updateTextUI();
				drawWave();
			},
			function()
			{
				status = 'File dialog canceled.';
				updateTextUI();
			},
			function()
			{
				status = 'Could not open file dialog.';
				updateTextUI();
			},
			'audio/*', // Android MIME
			'*.mp3;*.ogg;*.wav;*.flac', // desktop filter
			'.mp3,.ogg,.wav,.flac,audio/mpeg,audio/ogg,audio/wav,audio/x-wav,audio/flac' // HTML5 accept
		);
		#end
	}

	#if android
	function loadFromPath(path:String, name:String):Void
	{
		try
		{
			var t:AudioTrack = AudioTrack.loadFromFile(path, name);
			if (t == null)
			{
				status = 'Failed: ' + AudioTrack.lastError;
				track = null;
			}
			else
			{
				track = t;
				track.volume = volume;
				track.loop = looping;
				status = 'Loaded. Press PLAY.';
				lastFinished = false;
				displayProgress = 0;
			}
		}
		catch (e:Dynamic)
		{
			track = null;
			status = 'Failed: ' + Std.string(e);
		}
		updateTextUI();
		drawWave();
	}
	#end

	function togglePlay():Void
	{
		if (track == null)
		{
			status = 'No file loaded.';
			return;
		}
		if (track.playing)
		{
			track.pause();
			status = 'Paused';
		}
		else
		{
			if (track.position >= track.duration - 1)
				track.position = 0;
			track.play();
			lastFinished = false;
			status = 'Playing';
		}
	}

	function stopPlayback():Void
	{
		if (track == null)
			return;
		track.stop();
		displayProgress = 0;
		lastFinished = false;
		status = 'Stopped';
	}

	function goBack():Void
	{
		if (track != null)
		{
			track.destroy();
			track = null;
		}
		if (FlxG.sound.music != null && !FlxG.sound.music.playing)
			FlxG.sound.music.play();
		FlxG.switchState(new MainMenuState());
	}

	override function destroy():Void
	{
		if (track != null)
		{
			track.destroy();
			track = null;
		}
		super.destroy();
	}

	function drawWave():Void
	{
		if (waveBitmap == null)
			return;
		waveBitmap.fillRect(waveBitmap.rect, 0x00000000);
		// 细中线 + 随进度的刻度，纯装饰，不依赖 PCM
		for (x in 0...WAVE_W)
		{
			var y:Int = Std.int(WAVE_H * 0.5);
			waveBitmap.setPixel32(x, y, 0x33FFFFFF);
			if (x % 40 == 0)
			{
				waveBitmap.setPixel32(x, y - 8, 0x5557F287);
				waveBitmap.setPixel32(x, y + 8, 0x5557F287);
			}
		}
		waveSprite.pixels = waveBitmap;
	}

	function refreshButtons():Void
	{
		var has:Bool = track != null;
		playBtn.setText(track != null && track.playing ? 'PAUSE' : 'PLAY');
		playBtn.enabled = has;
		stopBtn.enabled = has;
		seekBackBtn.enabled = has;
		seekFwdBtn.enabled = has;
		volDownBtn.enabled = has;
		volUpBtn.enabled = has;
		loopBtn.enabled = has;
		openBtn.syncVisual();
		playBtn.syncVisual();
		stopBtn.syncVisual();
		seekBackBtn.syncVisual();
		seekFwdBtn.syncVisual();
		volDownBtn.syncVisual();
		volUpBtn.syncVisual();
		loopBtn.syncVisual();
		backBtn.syncVisual();
	}
}

/**
 *  播放器专用按钮，沿用 MidiPlayerState 里的按钮视觉，避免引入语言依赖。
 */
class AudioButton
{
	static inline var COLOR_NORMAL:Int = 0xFF333344;
	static inline var COLOR_HOVER:Int = 0xFF44445C;
	static inline var COLOR_PRESSED:Int = 0xFF2A2A38;
	static inline var COLOR_DISABLED:Int = 0xFF26262E;
	static inline var COLOR_ACCENT:Int = 0xFF57F287;
	static inline var COLOR_TEXT:Int = 0xFFFFFFFF;

	static inline var STATE_NORMAL:Int = 0;
	static inline var STATE_HOVER:Int = 1;
	static inline var STATE_PRESSED:Int = 2;
	static inline var STATE_DISABLED:Int = 3;

	public var bg(default, null):FlxSprite;
	public var text(default, null):FlxText;

	var border:FlxSprite;
	var state:Int = -1;
	var host:flixel.FlxState;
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
		if (text.text != value)
			text.text = value;
	}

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

	public function syncVisual():Void
	{
		var s:Int = STATE_NORMAL;
		if (!enabled)
			s = STATE_DISABLED;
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

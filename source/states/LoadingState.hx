package states;

import lime.app.Future;
import sys.thread.FixedThreadPool;
import haxe.Json;
import lime.utils.Assets;
import openfl.display.BitmapData;
import openfl.utils.AssetType;
import openfl.utils.Assets as OpenFlAssets;
import flixel.graphics.FlxGraphic;
import flixel.system.FlxAssets;
import flixel.FlxState;
import flash.media.Sound;
import backend.Song;
import backend.StageData;
import objects.Character;
import sys.thread.Thread;
import sys.thread.Mutex;
import objects.Note;
import objects.NoteSplash;
import objects.NoteHoldCover;
import substates.PauseSubState;
#if HSCRIPT_ALLOWED
import psychlua.HScript;
import crowplexus.iris.Iris;
import crowplexus.hscript.Expr.Error as IrisError;
import crowplexus.hscript.Printer;
#end

class LoadingState extends MusicBeatState
{
	public static var loaded:Int = 0;
	public static var loadMax:Int = 0;

	// 当前正在解码的资源名（由加载 worker 线程写入，主线程读取显示）。
	// 用独立 mutex 保护；只存名字，不存 BitmapData，避免额外持有大对象。
	static var decodeMutex:Mutex = new Mutex();
	static var activeDecodes:Array<String> = [];
	static var lastDecodedName:String = '';
	static var lastDecodedMs:Int = 0;

	static function pushDecode(name:String):Void
	{
		decodeMutex.acquire();
		activeDecodes.push(name);
		decodeMutex.release();
	}

	static function popDecode(name:String, ms:Int = -1):Void
	{
		decodeMutex.acquire();
		var idx:Int = activeDecodes.lastIndexOf(name);
		if (idx >= 0) activeDecodes.splice(idx, 1);
		if (ms >= 80)
		{
			lastDecodedName = name;
			lastDecodedMs = ms;
		}
		decodeMutex.release();
	}

	static function snapshotDecoding():Array<String>
	{
		decodeMutex.acquire();
		var out:Array<String> = activeDecodes.copy();
		decodeMutex.release();
		return out;
	}

	static function snapshotLastDecoded():String
	{
		decodeMutex.acquire();
		var out:String = lastDecodedName;
		var ms:Int = lastDecodedMs;
		decodeMutex.release();
		return ms > 0 ? out + ' (' + ms + 'ms)' : '';
	}

	// 进歌加载耗时诊断：从 prepareToSong 开始计时，完成时打一条总耗时
	static var _loadStartMs:Float = 0;
	static var _loadCompleteLogged:Bool = false;

	// ===== release 编译也有效的加载诊断日志 =====
	// 不依赖 trace()/debug 宏：直接追加写 logs/loading_trace.txt。
	// 每次 prepareToSong() 会清空文件，所以文件里只有最近一次进歌的完整过程。
	#if sys
	static var loadTraceReady:Bool = false;
	static var loadTracePath:String = '';
	static var loadTraceStart:Float = 0;
	static var loadTraceMutex:Mutex = new Mutex();
	static var loadTraceFrameTick:Float = 0;
	// ATLAS WAIT 每帧都会走到，全量写盘会刷屏且增加加载期 IO；只在 idx 变化或每 0.5s 记一次。
	static var atlasWaitTraceTick:Float = 0;
	static var atlasWaitTraceIdx:Int = -1;

	static function loadTrace(msg:String):Void
	{
		if (!loadTraceReady) return;
		var ms:Int = Math.round((haxe.Timer.stamp() - loadTraceStart) * 1000);
		var line:String = '+' + ms + 'ms ' + msg;
		try
		{
			loadTraceMutex.acquire();
			var out = sys.io.File.append(loadTracePath, false);
			out.writeString(line + '\n');
			out.close();
			loadTraceMutex.release();
		}
		catch (e:Dynamic)
		{
			try loadTraceMutex.release() catch (_:Dynamic) {}
		}
	}

	// 读取图集优化 manifest。仅在存在且 enabled=true 时返回提示文案。
	// 该函数只在 LoadingState.create() 调用一次，失败一律静默（不影响加载流程）。
	static function readAtlasOptimizationLabel():String
	{
		#if sys
		try
		{
			var path:String = 'assets/shared/atlas_repack_manifest.json';
			if (!sys.FileSystem.exists(path)) return '';
			var raw:String = sys.io.File.getContent(path);
			var data:Dynamic = haxe.Json.parse(raw);
			if (data == null || data.enabled != true) return '';
			var count:Int = 0;
			var list:Array<Dynamic> = cast data.atlases;
			if (list != null)
			{
				count = list.length;
			}
			return 'Compact atlases: ON' + (count > 0 ? ' (' + count + ' optimized)' : '');
		}
		catch (e:Dynamic)
		{
			return '';
		}
		#else
		return '';
		#end
	}

	// 汇总当前真正生效的优化开关，避免显示"看起来开了但没生效"的项。
	// atlas manifest 只读一次并缓存：这个函数每帧调用，不能每帧碰磁盘。
	static var _cachedAtlasLabel:String = null;
	static var _cachedOptLabel:String = '';
	static var _cachedOptPrefs:Int = -1;

	static function buildOptimizationLabel():String
	{
		// 优化开关只在进入 LoadingState 时可能变化；用设置字段的校验和缓存，
		// 避免每帧拼字符串 + 每帧读 manifest 文件。
		var prefs = ClientPrefs.data;
		var sig:Int = (prefs.streamSongAudio ? 1 : 0) | (prefs.cacheOnGPU ? 2 : 0)
			| (prefs.scriptAssetPreload ? 4 : 0) | (prefs.loadingThreadCount << 8);
		if (sig == _cachedOptPrefs && _cachedAtlasLabel != null)
			return _cachedOptLabel;
		_cachedOptPrefs = sig;

		var parts:Array<String> = [];

		// 流式音频只在 sys 平台 + ogg + 解码链路可用时才真正生效
		#if (sys && lime_vorbis)
		if (prefs.streamSongAudio) parts.push('Audio stream ON');
		#else
		parts.push('Audio stream N/A');
		#end

		// GPU 缓存
		if (prefs.cacheOnGPU) parts.push('GPU cache ON');

		// 脚本资源预扫描
		#if sys
		if (prefs.scriptAssetPreload) parts.push('Script scan ON');
		#end

		// 加载线程数
		parts.push('Threads ' + prefs.loadingThreadCount);

		// 图集紧凑重排（有 manifest 才显示），只在缓存未建立时读一次磁盘
		if (_cachedAtlasLabel == null)
			_cachedAtlasLabel = readAtlasOptimizationLabel();
		if (_cachedAtlasLabel.length > 0) parts.push(_cachedAtlasLabel);

		_cachedOptLabel = parts.join('  |  ');
		return _cachedOptLabel;
	}

	static function loadTraceInit(songName:String):Void
	{
		#if sys
		try
		{
			var folder:String = #if android mobile.backend.StorageUtil.getExternalStorageDirectory() + #else Sys.getCwd() + #end 'logs/';
			if (!sys.FileSystem.exists(folder)) sys.FileSystem.createDirectory(folder);
			loadTracePath = folder + 'loading_trace.txt';
			sys.io.File.saveContent(loadTracePath, '');
			loadTraceStart = haxe.Timer.stamp();
			loadTraceReady = true;
			loadTrace('=== prepareToSong song=' + songName
				+ ' stream=' + ClientPrefs.data.streamSongAudio
				+ ' cacheOnGPU=' + ClientPrefs.data.cacheOnGPU
				+ ' scriptAssetPreload=' + ClientPrefs.data.scriptAssetPreload
				+ ' loadingThreads=' + ClientPrefs.data.loadingThreadCount
				+ ' usePredecodedCache=' + ClientPrefs.data.usePredecodedCache);
		}
		catch (e:Dynamic)
		{
			loadTraceReady = false;
			trace('[Loading] trace init failed: $e');
		}
		#end
	}
	#end

	inline static function loadTraceD(msg:String):Void
	{
		#if sys
		loadTrace(msg);
		#end
	}

	static function mapCount<TK, TV>(m:Map<TK, TV>):Int
	{
		var n:Int = 0;
		for (_ in m.keys()) n++;
		return n;
	}

	static var originalBitmapKeys:Map<String, String> = [];
	static var requestedBitmaps:Map<String, BitmapData> = [];
	static var mutex:Mutex;

	// 真实进度：loaded 只数 worker 任务返回，不代表资源已真正可用。
	// cacheDoneCount 只在图片被主线程 cacheBitmap（或确认已缓存/失败）后递增；
	// atlasPlanned 在 startThreads 里按同一条件预先统计，保证进度分母从一开始就是完整的。
	static var cacheDoneCount:Int = 0;
	static var atlasPlanned:Int = 0;
	static var progressDone:Int = 0;
	static var progressTotal:Int = 0;
	// 已在缓存里命中、无需解码/上传的图片，不进入进度显示
	static var skippedImagesTotal:Int = 0;
	static var skippedImagesDone:Int = 0;
	static var imageCacheTotal:Int = 0;
	// 实际投递到线程池的任务数/已返回数，与 loaded 分离：
	// loaded 语义混乱（含缓存命中项），完成判定必须用这个。
	static var tasksTotal:Int = 0;
	static var tasksDone:Int = 0;

	inline static function markImageCacheDone()
	{
		if (mutex != null)
		{
			mutex.acquire();
			cacheDoneCount++;
			mutex.release();
		}
		else
			cacheDoneCount++;
	}

	inline static function markImageSkipped()
	{
		if (mutex != null)
		{
			mutex.acquire();
			skippedImagesDone++;
			mutex.release();
		}
		else
			skippedImagesDone++;
	}

	inline static function imageRequestKey(key:String):String
	{
		var k:String = 'images/$key';
		#if TRANSLATIONS_ALLOWED k = LanguageBasic.getFileTranslation(k); #end
		if (k.lastIndexOf('.') < 0) k += '.png';
		return k;
	}

	@:access(flixel.system.frontEnds.BitmapFrontEnd._cache)
	static function isImageAlreadyCached(key:String):Bool
	{
		var k:String = imageRequestKey(key);
		if (Paths.currentTrackedAssets.exists(k)) return true;
		return FlxG.bitmap._cache.exists(k) && FlxG.bitmap._cache.get(k) != null;
	}

	@:access(backend.Paths._atlasCache)
	static function isSparrowAtlasCached(key:String):Bool
	{
		var k:String = 'Sparrow|$key';
		if (!Paths._atlasCache.exists(k)) return false;
		var cached:flixel.graphics.frames.FlxAtlasFrames = Paths._atlasCache.get(k);
		if (cached == null) return true;
		return cached.parent != null && cached.parent.bitmap != null && FlxG.bitmap.get(cached.parent.key) == cached.parent;
	}

	// 保护 imagesToPrepare：prepare() / preloadCharacter() 可能被多个加载线程调用
	static var prepareMutex:Mutex = new Mutex();
	// 串行化 Sound.fromFile：并发解码同一/不同音频在部分设备上会触发 native 异常（hxSehException）
	static var soundMutex:Mutex = new Mutex();
	// 脚本扫描结果先存独立列表，等所有加载线程结束后由 startThreads 合并，避免并发写 imagesToPrepare
	static var _scannedImages:Array<String> = [];
	static var _scannedChars:Array<String> = [];
	static var _scannedSounds:Array<String> = [];
	static var _scannedMusic:Array<String> = [];
	// 脚本正文缓存：首次进歌读盘后缓存，后续歌曲不再重复 readDirectory/File.getContent。
	// 脚本在运行期不会变，缓存到进程结束即可；这样“所有 mod 的全局 scripts”也能兼容而不反复付 I/O 成本。
	static var _scriptContentCache:Map<String, String> = new Map();
	static var threadPool:FixedThreadPool = null;

	function new(target:FlxState, stopMusic:Bool)
	{
		this.target = target;
		this.stopMusic = stopMusic;

		super();
	}

	inline static public function loadAndSwitchState(target:FlxState, stopMusic = false, intrusive:Bool = true)
		MusicBeatState.switchState(getNextState(target, stopMusic, intrusive));

	var target:FlxState = null;
	var stopMusic:Bool = false;
	var dontUpdate:Bool = false;

	var barGroup:FlxSpriteGroup;
	var bar:FlxSprite;
	var barWidth:Int = 0;
	var intendedPercent:Float = 0;
	var curPercent:Float = 0;
	var stateChangeDelay:Float = 0;

	#if PSYCH_WATERMARKS
	var logo:FlxSprite;
	var pessy:FlxSprite;
	var loadingText:FlxText;
	// 加载状态提示（固定英文，不进语言系统，避免改动三份语言包）：
	// 第一行 = 当前实际生效的优化开关；第二行 = 正在解码的资源名。
	var optStatusText:FlxText = null;
	var decodeStatusText:FlxText = null;
	var lastDecodeText:String = '';

	var shakeFl:Float;
	var shakeMult:Float = 0;

	var isSpinning:Bool = false;
	var spawnedPessy:Bool = false;
	var pressedTimes:Int = 0;
	#else
	var funkay:FlxSprite;
	#end

	#if HSCRIPT_ALLOWED
	var hscript:HScript;
	#end

	override function create()
	{
		// 加载新内容前先回收上一场景 / 上一首曲的资源。
		// 否则新旧资源会同时驻留，导致峰值内存翻倍、长时间游玩后越积越多。
		// 顺序与 P-Slice 的 LoadingState 一致：先清未跟踪的 FlxG.bitmap，再按本地引用表清理。
		Paths.clearStoredMemory();
		Paths.clearUnusedMemory();

		persistentUpdate = true;
		barGroup = new FlxSpriteGroup();
		add(barGroup);

		var barBack:FlxSprite = new FlxSprite(0, 660).makeGraphic(1, 1, FlxColor.BLACK);
		barBack.scale.set(FlxG.width - 300, 25);
		barBack.updateHitbox();
		barBack.screenCenter(X);
		barGroup.add(barBack);

		bar = new FlxSprite(barBack.x + 5, barBack.y + 5).makeGraphic(1, 1, FlxColor.WHITE);
		bar.scale.set(0, 15);
		bar.updateHitbox();
		barGroup.add(bar);
		barWidth = Std.int(barBack.width - 10);

		#if HSCRIPT_ALLOWED
		if (Mods.currentModDirectory != null && Mods.currentModDirectory.trim().length > 0)
		{
			var scriptPath:String = 'mods/${Mods.currentModDirectory}/data/LoadingScreen.hx'; // mods/My-Mod/data/LoadingScreen.hx
			if (FileSystem.exists(scriptPath))
			{
				try
				{
					hscript = new HScript(null, scriptPath);
					hscript.set('getLoaded', function() return loaded);
					hscript.set('getLoadMax', function() return loadMax);
					hscript.set('barBack', barBack);
					hscript.set('bar', bar);

					if (hscript.exists('onCreate'))
					{
						hscript.call('onCreate');
						trace('initialized hscript interp successfully: $scriptPath');
						return super.create();
					}
					else
					{
						trace('"$scriptPath" contains no \"onCreate" function, stopping script.');
					}
				}
				catch (e:IrisError)
				{
					var pos:HScriptInfos = cast {fileName: scriptPath, showLine: false};
					Iris.error(Printer.errorToString(e, false), pos);
					var hscript:HScript = cast(Iris.instances.get(scriptPath), HScript);
				}
				if (hscript != null)
					hscript.destroy();
				hscript = null;
			}
		}
		#end

		#if PSYCH_WATERMARKS // PSYCH LOADING SCREEN
		var bg = new FlxSprite().loadGraphic(Paths.image('menuDesat'));
		bg.antialiasing = ClientPrefs.data.antialiasing;
		bg.setGraphicSize(Std.int(FlxG.width));
		bg.color = 0xFFD16FFF;
		bg.updateHitbox();
		addBehindBar(bg);

		loadingText = new FlxText(0, 600, FlxG.width, 'Loading assets 0% (0/0)', 32);
		loadingText.setFormat(Paths.font("vcr.ttf"), 32, FlxColor.WHITE, CENTER, OUTLINE_FAST, FlxColor.BLACK);
		loadingText.borderSize = 2;
		// 最大宽度与画面同宽，避免原文案在窄框内被裁剪
		loadingText.wordWrap = false;
		addBehindBar(loadingText);

		// 一行优化状态 + 一行正在解码的资源名。放在主进度文本上方，
		// 避免与下方的进度条（y=660）重叠。
		optStatusText = new FlxText(0, 562, FlxG.width, buildOptimizationLabel(), 14);
		optStatusText.setFormat(Paths.font("vcr.ttf"), 14, 0xFFB0FFC0, CENTER, OUTLINE_FAST, FlxColor.BLACK);
		optStatusText.borderSize = 1.25;
		optStatusText.wordWrap = false;
		addBehindBar(optStatusText);

		decodeStatusText = new FlxText(0, 580, FlxG.width, '', 14);
		decodeStatusText.setFormat(Paths.font("vcr.ttf"), 14, 0xFFFFD98A, CENTER, OUTLINE_FAST, FlxColor.BLACK);
		decodeStatusText.borderSize = 1.25;
		decodeStatusText.wordWrap = false;
		addBehindBar(decodeStatusText);

		logo = new FlxSprite(0, 0).loadGraphic(Paths.image('loading_screen/icon'));
		logo.antialiasing = ClientPrefs.data.antialiasing;
		logo.scale.set(0.75, 0.75);
		logo.updateHitbox();
		logo.screenCenter();
		logo.x -= 50;
		logo.y -= 40;
		addBehindBar(logo);
		#else // BASE GAME LOADING SCREEN
		var bg = new FlxSprite().makeGraphic(1, 1, 0xFFCAFF4D);
		bg.scale.set(FlxG.width, FlxG.height);
		bg.updateHitbox();
		bg.screenCenter();
		addBehindBar(bg);

		funkay = new FlxSprite(0, 0).loadGraphic(Paths.image('funkay'));
		funkay.antialiasing = ClientPrefs.data.antialiasing;
		funkay.setGraphicSize(0, FlxG.height);
		funkay.updateHitbox();
		addBehindBar(funkay);
		#end
		super.create();

		if (stateChangeDelay <= 0 && checkLoaded())
		{
			dontUpdate = true;
			onLoad();
		}
	}

	function addBehindBar(obj:flixel.FlxBasic)
	{
		insert(members.indexOf(barGroup), obj);
	}

	var transitioning:Bool = false;
	// 加载真正完成先停一小会儿，让进度条/文本有机会完整渲染到 100% 再转场
	var barSettleDelay:Float = -1;
	// 一旦检测到完成就锁存，避免 checkLoaded() 的边界波动让停顿计时反复归零
	var loadDoneDetected:Bool = false;
	var lastTracedPercent:Float = -1;

	override function update(elapsed:Float)
	{
		super.update(elapsed);
		if (dontUpdate)
			return;

		if (!transitioning)
		{
			if (!loadDoneDetected && !finishedLoading && checkLoaded())
			{
				loadDoneDetected = true;
				// 先强制填满一次，保证至少有一帧能渲染出 100%
				barSettleDelay = 0.15;
				intendedPercent = 1;
				progressDone = progressTotal;
				curPercent = 1;
				bar.scale.x = barWidth;
				bar.updateHitbox();
				trace('[Loading] done detected, settle=' + barSettleDelay + ' stateChangeDelay=' + stateChangeDelay);
				loadTraceD('DONE DETECTED tasks=' + tasksDone + '/' + tasksTotal
					+ ' loaded=' + loaded + '/' + loadMax
					+ ' skipped=' + skippedImagesDone + '/' + skippedImagesTotal
					+ ' cache=' + cacheDoneCount + '/' + imageCacheTotal
					+ ' pending=' + mapCount(requestedBitmaps)
					+ ' atlas=' + atlasQueueIdx + '/' + atlasPlanned
					+ ' progress=' + Math.round(calcProgress() * 100) + '%');
			}

			if (loadDoneDetected)
			{
				if (barSettleDelay > 0)
					barSettleDelay -= elapsed;
				if (stateChangeDelay > 0)
					stateChangeDelay = Math.max(0, stateChangeDelay - elapsed);
				if (barSettleDelay <= 0 && stateChangeDelay <= 0)
				{
					loadTraceD('SWITCH STATE elapsed=' + Math.round((haxe.Timer.stamp() - _loadStartMs) * 1000) + 'ms');
					transitioning = true;
					onLoad();
					return;
				}
				// 停顿期间锁死 100%，避免进度条来回插值闪烁
				intendedPercent = 1;
				progressDone = progressTotal;
			}
			else
			{
				var p:Float = calcProgress();
				if (lastTracedPercent >= 0 && p - lastTracedPercent > 0.15)
					loadTraceD('PERCENT JUMP ' + Math.round(lastTracedPercent * 100) + '% -> '
						+ Math.round(p * 100) + '% tasks=' + tasksDone + '/' + tasksTotal
						+ ' loaded=' + loaded + '/' + loadMax
						+ ' cache=' + cacheDoneCount + '/' + imageCacheTotal
						+ ' pending=' + mapCount(requestedBitmaps));
				lastTracedPercent = p;
				intendedPercent = p;
			}
		}

		if (curPercent != intendedPercent)
		{
			if (Math.abs(curPercent - intendedPercent) < 0.001)
				curPercent = intendedPercent;
			else
				curPercent = FlxMath.lerp(intendedPercent, curPercent, Math.exp(-elapsed * 15));

			bar.scale.x = barWidth * curPercent;
			bar.updateHitbox();
		}

		#if HSCRIPT_ALLOWED
		if (hscript != null)
		{
			if (hscript.exists('onUpdate'))
				hscript.call('onUpdate', [elapsed]);
			return;
		}
		#end

		#if PSYCH_WATERMARKS // PSYCH LOADING SCREEN
		shakeFl += elapsed * 3000;
		// 固定英文进度文案，不进入多语言系统，避免改动语言包。
		// 百分比与计数都来自 calcProgress() 的三阶段真实进度。
		var percent:Int = Std.int(Math.min(1.0, intendedPercent) * 100);
		loadingText.text = 'Loading assets ' + percent + '% (' + progressDone + '/' + progressTotal + ')';

		// 优化状态（相对固定，仍每帧刷新以便设置变更即时反映）
		if (optStatusText != null)
			optStatusText.text = buildOptimizationLabel();

		// 正在解码的资源名：多个 worker 并发时挤在一行显示，超过 3 个用 +N 折叠。
		if (decodeStatusText != null)
		{
			var active:Array<String> = snapshotDecoding();
			var label:String = '';
			if (active.length > 0)
			{
				var shown:Array<String> = active.slice(0, 3);
				label = 'Decoding: ' + shown.join(', ');
				if (active.length > 3) label += ' +' + (active.length - 3);
			}
			else
			{
				var last:String = snapshotLastDecoded();
				label = last.length > 0 ? 'Last decoded: ' + last : '';
			}
			if (label != lastDecodeText)
			{
				lastDecodeText = label;
				decodeStatusText.text = label;
			}
		}

		if (!spawnedPessy)
		{
			if (!transitioning && (controls.ACCEPT || FlxG.touches.getFirst() != null && FlxG.touches.getFirst().justPressed))
			{
				shakeMult = 1;
				FlxG.sound.play(Paths.sound('cancelMenu'));
				pressedTimes++;
			}
			shakeMult = Math.max(0, shakeMult - elapsed * 5);
			logo.offset.x = Math.sin(shakeFl * Math.PI / 180) * shakeMult * 100;

			if (pressedTimes >= 5)
			{
				FlxG.camera.fade(0xAAFFFFFF, 0.5, true);
				logo.visible = false;
				spawnedPessy = true;
				stateChangeDelay = 5;
				FlxG.sound.play(Paths.sound('secret'));

				pessy = new FlxSprite(700, 140);
				pessy.frames = Paths.getSparrowAtlas('loading_screen/pessy');
				pessy.animation.addByPrefix('run', 'run', 24, true);
				pessy.animation.addByPrefix('spin', 'spin', 24, true);
				pessy.antialiasing = ClientPrefs.data.antialiasing;
				pessy.flipX = (logo.offset.x > 0);
				pessy.visible = false;

				new FlxTimer().start(0.01, function(tmr:FlxTimer)
				{
					pessy.x = FlxG.width + 200;
					pessy.velocity.x = -1100;
					if (pessy.flipX)
					{
						pessy.x = -pessy.width - 200;
						pessy.velocity.x *= -1;
					}

					pessy.visible = true;
					pessy.animation.play('run', true);
					#if ACHIEVEMENTS_ALLOWED Achievements.unlock('pessy_easter_egg'); #end

					insert(members.indexOf(loadingText), pessy);
				});
			}
		}
		else if (!isSpinning && (pessy.flipX && pessy.x > FlxG.width) || (!pessy.flipX && pessy.x < -pessy.width))
		{
			isSpinning = true;
			pessy.animation.play('spin', true);
			pessy.flipX = false;
			pessy.x = 500;
			pessy.y = FlxG.height + 500;
			pessy.velocity.x = 0;
			FlxTween.tween(pessy, {y: 10}, 0.65, {ease: FlxEase.quadOut});
		}
		#end
	}

	#if HSCRIPT_ALLOWED
	override function destroy()
	{
		if (hscript != null)
		{
			if (hscript.exists('onDestroy'))
				hscript.call('onDestroy');
			hscript.destroy();
		}
		hscript = null;
		super.destroy();
	}
	#end

	var finishedLoading:Bool = false;

	function onLoad()
	{
		_loaded();

		if (stopMusic && FlxG.sound.music != null)
			FlxG.sound.music.stop();

		// 不要在这里隐藏相机：PlayState.create() 是同步阻塞的，期间没有新帧渲染，
		// 保留上一帧（加载界面 / Blue Archive 过场）比强制黑屏观感好得多。
		MusicBeatState.switchState(target);
		transitioning = true;
		finishedLoading = true;
	}

	static function _loaded()
	{
		loaded = 0;
		loadMax = 0;
		initialThreadCompleted = true;
		isIntrusive = false;

		// 有可视化过场（Blue Archive / V-Slice 等）时不要跳过，让它在 PlayState.create() 阻塞期间留在画面上；
		// 只有 None 才跳过，避免多等 0.5s。
		var fadeStyle:String = ClientPrefs.data.customFadeStyle;
		var skipTransition:Bool = (fadeStyle == null || fadeStyle.length == 0 || fadeStyle == 'None');
		FlxTransitionableState.skipNextTransIn = skipTransition;
		// 这一次进游戏的过场右下角不用单调的 Loading / Done
		if (!skipTransition)
			backend.CustomFadeTransition.forceEventText = 'Get Ready!';
		if (threadPool != null)
			threadPool.shutdown(); // kill all workers safely
		threadPool = null;
		mutex = null;
	}

	// 进度基于三阶段真实工作量：worker 解码 + 主线程 cache + 图集帧构建。
	// 只有这三段全做完才会显示 100%，不再出现“解码完就 100% 但还在上传纹理”的假完成。
	static function calcProgress():Float
	{
		// tasksDone 里包含缓存命中的图片任务，显示时扣掉它们。
		// 与 skippedImagesDone 在同一把锁里递增，不会在中间帧出现负数。
		var loadDone:Int = tasksDone - skippedImagesDone;
		if (loadDone < 0) loadDone = 0;
		if (loadDone > loadMax) loadDone = loadMax;
		var cacheDone:Int = cacheDoneCount;
		if (cacheDone > imageCacheTotal) cacheDone = imageCacheTotal;
		var atlasDone:Int = atlasQueueIdx;
		if (atlasDone > atlasPlanned) atlasDone = atlasPlanned;

		progressTotal = loadMax + imageCacheTotal + atlasPlanned;
		progressDone = loadDone + cacheDone + atlasDone;
		// 全部资源都在缓存里、没有实际工作时要直接显示完成，而不是 0%
		if (progressTotal <= 0) return 1;
		return Math.min(1.0, progressDone / progressTotal);
	}

	public static function checkLoaded():Bool
	{
		// 分帧缓存后台预解码的 Bitmap（每帧至多 4 张），避免最后一条线程完成时大量 bitmap 同帧 cacheBitmap 造成进度条卡住。
		// 注意：以前这里把整个 map 换出来，预算用完时 break 只把“当前一张”放回去，
		// 剩下的十几张会被永久丢弃 —— 这就是进度卡在 79% 然后被强制补成 100% 的根因。
		// 现在改成按 key 快照，逐张从原 map 移除；没轮到的自然留在原 map 里，下一帧继续。
		var pendingKeys:Array<String> = [];
		if (mutex != null) mutex.acquire();
		for (k in requestedBitmaps.keys()) pendingKeys.push(k);
		if (mutex != null) mutex.release();

		var drainBudget:Int = 4;
		var drainedCount:Int = 0;
		for (key in pendingKeys)
		{
			if (drainBudget <= 0) break;
			drainedCount++;
			if (mutex != null) mutex.acquire();
			var bitmap:BitmapData = requestedBitmaps.get(key);
			var origKey:String = originalBitmapKeys.get(key);
			requestedBitmaps.remove(key);
			originalBitmapKeys.remove(key);
			if (mutex != null) mutex.release();

			var __cacheT0:Float = haxe.Timer.stamp();
			var cachedOk:Bool = bitmap != null && Paths.cacheBitmap(origKey, bitmap) != null;
			var __cacheMs:Int = Math.round((haxe.Timer.stamp() - __cacheT0) * 1000);
			// 只记录异常/大图/慢图，普通小图由 DRAIN + SNAPSHOT 汇总覆盖
			var __huge:Bool = bitmap != null && (bitmap.width >= 4096 || bitmap.height >= 4096);
			if (!cachedOk || __huge || __cacheMs >= 50)
				loadTraceD('CACHE IMAGE ' + origKey
					+ ' ' + (cachedOk ? 'ok' : 'FAIL')
					+ ' ' + __cacheMs + 'ms'
					+ ' ' + (bitmap != null ? bitmap.width + 'x' + bitmap.height : 'null'));
			if (!cachedOk)
				trace('failed to cache image $key');
			// 无论成功/失败，这张图在主线程的缓存阶段都结束了
			if (mutex != null)
			{
				mutex.acquire();
				cacheDoneCount++;
				mutex.release();
			}
			else
				cacheDoneCount++;
			drainBudget--;
		}
		if (pendingKeys.length > 0)
			loadTraceD('DRAIN processed=' + drainedCount + '/' + pendingKeys.length
				+ ' pending=' + mapCount(requestedBitmaps));

		// 重要：完成判定必须用 tasksDone/tasksTotal，不能用 loaded。
		// loaded 会把“缓存命中、无需解码”的图片任务也数进去，导致它提前追上 loadMax。
		var workersDone:Bool = initialThreadCompleted && (tasksTotal <= 0 || tasksDone >= tasksTotal);
		// 图片必须全部走完主线程 cache（成功/确认已缓存/缺失失败都算结掉），否则进度还没满就转场
		var cacheDone:Bool = cacheDoneCount >= imageCacheTotal;
		// 预加载线程全部完成后（此时 FlxGraphic 都已注册），从预加载列表中筛出 sparrow 图集
		if (!_atlasQueueBuilt && workersDone && cacheDone && !requestedBitmaps.keys().hasNext())
		{
			_atlasQueueBuilt = true;
			loadTraceD('ATLAS QUEUE ready=' + atlasQueue.length + ' planned=' + atlasPlanned);
		}

		// 每帧至多构建一个 FlxAtlasFrames（XML 解析 + 帧切分），分摊到加载条期间，避免 create() 首帧卡顿。
		// 关键：必须等位图本身已由主线程 cacheBitmap 注册后再构建。否则 getSparrowAtlas 内部 image()
		// 缓存未命中会回退同步原生解码（大图 1 秒级），既抵消预解码缓存收益又重复解码一次。
		// 兜底 forceAll：所有 worker 与 cache 都结束后，仍未缓存的图（缺失/失败）强制构建，避免死等。
		if (atlasQueueIdx < atlasQueue.length)
		{
			var forceAll:Bool = workersDone && cacheDone && !requestedBitmaps.keys().hasNext();
			var scan:Int = atlasQueueIdx;
			var picked:Bool = false;
			while (scan < atlasQueue.length)
			{
				var candidate:String = atlasQueue[scan];
				if (forceAll || Paths.isImageCached(candidate))
				{
					// 把选中的候选换到游标位置，保持队列长度/atlasPlanned 不变
					atlasQueue[scan] = atlasQueue[atlasQueueIdx];
					atlasQueue[atlasQueueIdx] = candidate;
					var key:String = atlasQueue[atlasQueueIdx++];
					picked = true;
					try
					{
						var __atlasT0:Float = haxe.Timer.stamp();
						Paths.getSparrowAtlas(key);
						var __atlasMs:Int = Math.round((haxe.Timer.stamp() - __atlasT0) * 1000);
						if (__atlasMs >= 50)
						{
							loadTraceD('ATLAS BUILD SLOW ' + key + ' ' + __atlasMs + 'ms '
								+ atlasQueueIdx + '/' + atlasQueue.length);
							trace('[Loading] atlas slow: $key ${__atlasMs}ms');
						}
					}
					catch (e:Dynamic)
					{
						loadTraceD('ATLAS FAIL ' + key + ' ' + Std.string(e));
					}
					break;
				}
				scan++;
			}
			if (!picked)
			{
				var waitNow:Float = haxe.Timer.stamp();
				if (atlasQueueIdx != atlasWaitTraceIdx || waitNow - atlasWaitTraceTick >= 0.5)
				{
					atlasWaitTraceIdx = atlasQueueIdx;
					atlasWaitTraceTick = waitNow;
					loadTraceD('ATLAS WAIT idx=' + atlasQueueIdx + '/' + atlasQueue.length
						+ ' (bitmaps not cached yet)');
				}
			}
		}

		var done:Bool = (workersDone && cacheDone && atlasQueueIdx >= atlasQueue.length && !requestedBitmaps.keys().hasNext());
		// 每 500ms 打一次完整快照，定位是哪一段把进度推到 100%
		var __now:Float = haxe.Timer.stamp();
		if (__now - loadTraceFrameTick >= 0.5)
		{
			loadTraceFrameTick = __now;
			loadTraceD('SNAPSHOT done=' + done
				+ ' tasks=' + tasksDone + '/' + tasksTotal
				+ ' loaded=' + loaded + '/' + loadMax
				+ ' skipped=' + skippedImagesDone + '/' + skippedImagesTotal
				+ ' cache=' + cacheDoneCount + '/' + imageCacheTotal
				+ ' pending=' + mapCount(requestedBitmaps)
				+ ' atlas=' + atlasQueueIdx + '/' + atlasPlanned
				+ ' progress=' + Math.round(calcProgress() * 100) + '%');
		}
		if (done && !_loadCompleteLogged && _loadStartMs > 0)
		{
			_loadCompleteLogged = true;
			trace('[Loading] complete=' + Math.round((haxe.Timer.stamp() - _loadStartMs) * 1000) + 'ms images=' + imagesToPrepare.length);
		}

		return done;
	}

	public static function loadNextDirectory()
	{
		var directory:String = 'shared';
		var weekDir:String = StageData.forceNextDirectory;
		StageData.forceNextDirectory = null;

		if (weekDir != null && weekDir.length > 0 && weekDir != '')
			directory = weekDir;

		Paths.setCurrentLevel(directory);
		trace('Setting asset folder to ' + directory);
	}

	static var isIntrusive:Bool = false;

	static function getNextState(target:FlxState, stopMusic = false, intrusive:Bool = true):FlxState
	{
		if (!ClientPrefs.data.loadingScreen)
			intrusive = false;

		LoadingState.isIntrusive = intrusive;
		_startPool();
		loadNextDirectory();

		if (intrusive)
			return new LoadingState(target, stopMusic);

		if (stopMusic && FlxG.sound.music != null)
			FlxG.sound.music.stop();

		while (true)
		{
			if (checkLoaded())
			{
				_loaded();
				break;
			}
			else
				Sys.sleep(0.001);
		}
		return target;
	}

	static var imagesToPrepare:Array<String> = [];
	static var soundsToPrepare:Array<String> = [];
	static var musicToPrepare:Array<String> = [];
	// 暂停音乐单独走：流式开启时只预热 Vorbis 句柄（不整文件解码），
	// 不能混进 musicToPrepare —— 那批是三方脚本 Paths.music() 要用的整文件缓存。
	static var pauseMusicToPrepare:Array<String> = [];
	static var songsToPrepare:Array<String> = [];

	// 待预构建的 sparrow 图集队列：把 FlxAtlasFrames 构建（XML 解析 + 帧切分）
	// 从 PlayState.create() 前移到 LoadingState 主线程分帧完成，首次进歌也能命中 _atlasCache。
	static var atlasQueue:Array<String> = [];
	static var atlasQueueIdx:Int = 0;
	static var _atlasQueueBuilt:Bool = false;

	static function dedupeStrings(arr:Array<String>):Array<String>
	{
		if (arr == null) return [];
		var seen:Map<String, Bool> = new Map();
		var out:Array<String> = [];
		for (s in arr)
			if (s != null && !seen.exists(s))
			{
				seen.set(s, true);
				out.push(s);
			}
		return out;
	}

	public static function prepare(images:Array<String> = null, sounds:Array<String> = null, music:Array<String> = null)
	{
		prepareMutex.acquire();
		if (images != null)
			imagesToPrepare = imagesToPrepare.concat(images);
		if (sounds != null)
			soundsToPrepare = soundsToPrepare.concat(sounds);
		if (music != null)
			musicToPrepare = musicToPrepare.concat(music);
		prepareMutex.release();
	}

	#if sys
	// 脚本资源扫描：第三方 Lua/HScript 常在 onCreate/onCreatePost/顶层直接 Paths.image()、
	// makeLuaSprite()、addCharacterToList()，这些同步解码会让 PlayState.create 黑屏数秒。
	// 这里在 prepareToSong 阶段把脚本里能静态识别的资源提前塞进加载队列，由加载线程并行解码。
	static var _scriptImagePatterns:Array<EReg> = [
		~/Paths\.image\s*\(\s*['"]([^'"]+)['"]/,
		~/precacheImage\s*\(\s*['"]([^'"]+)['"]/,
		~/makeAnimatedLuaSprite\s*\(\s*[^,]+,\s*['"]([^'"]+)['"]/,
		~/makeLuaSprite\s*\(\s*[^,]+,\s*['"]([^'"]+)['"]/,
		~/Paths\.getSparrowAtlas\s*\(\s*['"]([^'"]+)['"]/,
		~/Paths\.getPackerAtlas\s*\(\s*['"]([^'"]+)['"]/,
		~/Paths\.getAsepriteAtlas\s*\(\s*['"]([^'"]+)['"]/,
		// 部分 HScript 直接 loadGraphic('images/...')，不走 Paths.image
		~/\.loadGraphic\s*\(\s*['"]([^'"]+)['"]/,
	];
	static var _scriptCharPattern:EReg = ~/addCharacterToList\s*\(\s*['"]([^'"}\n]+)['"]/;
	static var _scriptChangeCharPattern:EReg = ~/Change Character['"]\s*,\s*[^,]+,\s*['"]([^'"}\n]+)['"]/;
	// 部分 mod 用 createInstance(..., 'objects.Character', {x, y, 'char'}) 或 new Character(x,y,'char') 动态创建角色
	static var _scriptCreateCharPattern:EReg = ~/createInstance\s*\(\s*['"][^'"]+['"]\s*,\s*['"]objects\.Character['"]\s*,\s*\{[^}\n]*['"]([^'"}\n]+)['"]/;
	static var _scriptNewCharPattern:EReg = ~/new\s+Character\s*\(\s*[^,]+,\s*[^,]+,\s*['"]([^'"}\n]+)['"]/;
	static var _scriptSoundPattern:EReg = ~/precacheSound\s*\(\s*['"]([^'"]+)['"]/;
	static var _scriptMusicPattern:EReg = ~/precacheMusic\s*\(\s*['"]([^'"]+)['"]/;

	/** 扫描本局会加载的 Lua/HScript，把字面量资源加入预加载队列。 */
	static function scanScriptAssets(song:SwagSong, folder:String):Void
	{
		if (song == null) return;

		var __scanStart:Float = haxe.Timer.stamp();
		// 硬预算：脚本扫描绝不能把 Freeplay → LoadingState 的切换卡死。
		// 超时后放弃剩余扫描，没扫到的资源仍由 PlayState 按原逻辑加载。
		var __budget:Float = 5.0;
		function timedOut():Bool return haxe.Timer.stamp() - __scanStart > __budget;

		trace('[ScriptScan] start: $folder');
		var images:Map<String, Bool> = new Map();
		var chars:Map<String, Bool> = new Map();
		var sounds:Map<String, Bool> = new Map();
		var music:Map<String, Bool> = new Map();
		var events:Map<String, Bool> = new Map();

		function addImage(raw:String):Void
		{
			if (raw == null) return;
			var key:String = raw.trim();
			if (key.length == 0 || key.contains('$') || key.contains('..')) return;
			if (key.startsWith('images/')) key = key.substr('images/'.length);
			if (key.toLowerCase().endsWith('.png')) key = key.substr(0, key.length - 4);
			// 动态拼接（'stage/erpin3/' + image）会截到目录前缀，跳过避免无意义预加载
			if (key.length == 0 || key.endsWith('/') || images.exists(key)) return;
			images.set(key, true);
			_scannedImages.push(key);
		}

		function addChar(raw:String):Void
		{
			if (raw == null) return;
			var name:String = raw.trim();
			if (name.length == 0 || name.length > 64 || name.contains('$')) return;
			// 正则跨行/跨括号误捕获会产生 "}) addInstance(" 这类非法名字，直接拒绝，避免拼出坏路径
			for (bad in ['\n', '\r', '{', '}', '(', ')', '/', '\\', ':', '..'])
				if (name.contains(bad)) return;
			if (!chars.exists(name))
			{
				chars.set(name, true);
				_scannedChars.push(name);
			}
		}

		function normalizeSoundKey(raw:String, prefix:String):String
		{
			if (raw == null) return null;
			var name:String = raw.trim();
			if (name.length == 0 || name.contains('$')) return null;
			if (name.startsWith(prefix)) name = name.substr(prefix.length);
			var lower:String = name.toLowerCase();
			for (ext in ['.ogg', '.mp3', '.wav'])
				if (lower.endsWith(ext))
				{
					name = name.substr(0, name.length - ext.length);
					break;
				}
			return name.length == 0 ? null : name;
		}

		function addSound(raw:String):Void
		{
			var name:String = normalizeSoundKey(raw, 'sounds/');
			if (name == null || sounds.exists(name)) return;
			sounds.set(name, true);
			_scannedSounds.push(name);
		}

		function addMusic(raw:String):Void
		{
			var name:String = normalizeSoundKey(raw, 'music/');
			if (name == null || music.exists(name)) return;
			music.set(name, true);
			_scannedMusic.push(name);
		}

		// Haxe 的 EReg.match() 即使带 g 标志也不会推进匹配位置，
		// while (re.match(text)) 会反复命中第一处，等于死循环（hud.lua 因此卡到 5s 预算）。
		// 这里用 matchSub + matchedPos 手动推进。
		function eachMatch(re:EReg, text:String, cb:String->Void):Void
		{
			var pos:Int = 0;
			var total:Int = text.length;
			while (pos <= total)
			{
				if (!re.matchSub(text, pos)) break;
				var mp = re.matchedPos();
				cb(re.matched(1));
				var next:Int = mp.pos + mp.len;
				if (next <= pos) next = pos + 1; // 防零长度匹配死循环
				pos = next;
				if (timedOut()) return;
			}
		}

		function scanText(text:String):Void
		{
			if (text == null || text.length == 0 || timedOut()) return;
			for (re in _scriptImagePatterns)
				eachMatch(re, text, addImage);
			eachMatch(_scriptCharPattern, text, addChar);
			eachMatch(_scriptChangeCharPattern, text, addChar);
			eachMatch(_scriptCreateCharPattern, text, addChar);
			eachMatch(_scriptNewCharPattern, text, addChar);
			eachMatch(_scriptSoundPattern, text, addSound);
			eachMatch(_scriptMusicPattern, text, addMusic);
		}

		function scanFile(path:String):Void
		{
			if (path == null || timedOut()) return;
			try
			{
				var __statMs:Int = 0;
				var __readMs:Int = 0;
				var content:String = _scriptContentCache.get(path);
				if (content == null)
				{
					var __statT0:Float = haxe.Timer.stamp();
					if (!FileSystem.exists(path) || FileSystem.isDirectory(path)) return;
					// 跳过异常大的脚本，避免正则在大文件上长时间回溯
					if (FileSystem.stat(path).size > 1024 * 1024) return;
					__statMs = Math.round((haxe.Timer.stamp() - __statT0) * 1000);

					var __readT0:Float = haxe.Timer.stamp();
					content = File.getContent(path);
					__readMs = Math.round((haxe.Timer.stamp() - __readT0) * 1000);
					_scriptContentCache.set(path, content);
				}

				var __scanT0:Float = haxe.Timer.stamp();
				scanText(content);
				var __scanMs:Int = Math.round((haxe.Timer.stamp() - __scanT0) * 1000);
				var __fileMs:Int = __statMs + __readMs + __scanMs;
				if (__fileMs >= 50)
					trace('[ScriptScan] slow file: $path total=${__fileMs}ms stat=${__statMs} read=${__readMs} scan=${__scanMs}');
			}
			catch (e:Dynamic) {}
		}

		// data/<song>/events.json 里的 Change Character 也要预加载：
		// 很多模组把事件单独放 events.json，不在谱面 song.events 里（Pibby 的 noherofinn/finnanimstuff 就是）。
		function scanEventsJson(path:String):Void
		{
			if (path == null || timedOut()) return;
			try
			{
				var content:String = _scriptContentCache.get(path);
				if (content == null)
				{
					if (!FileSystem.exists(path) || FileSystem.isDirectory(path)) return;
					content = File.getContent(path);
					_scriptContentCache.set(path, content);
				}

				var json:Dynamic = Json.parse(content);
				if (json == null) return;
				var songJson:Dynamic = Reflect.field(json, 'song');
				var evs:Dynamic = songJson != null ? Reflect.field(songJson, 'events') : Reflect.field(json, 'events');
				if (evs == null) return;
				var arr:Array<Dynamic> = cast evs;
				if (arr == null) return;

				for (ev in arr)
				{
					if (ev == null || ev.length < 2) continue;
					var subs:Array<Dynamic> = cast ev[1];
					if (subs == null) continue;
					for (sub in subs)
					{
						if (sub == null || sub[0] == null) continue;
						var evName:String = Std.string(sub[0]);
						if (evName.length > 0) events.set(evName, true);
						if (evName == 'Change Character' && sub.length >= 3 && sub[2] != null)
							addChar(Std.string(sub[2]));
					}
				}
			}
			catch (e:Dynamic) {}
		}

		// 先按当前 mod / global mods / mods 根解析（与 PlayState 的 startLuasNamed 一致），再回退 shared。
		// 之前只用 getSharedPath() 会漏掉当前 mod 的 stages/characters/custom_events，舞台脚本因此扫不到。
		function scanResolved(file:String):Void
		{
			#if MODS_ALLOWED
			var resolved:String = Paths.modFolders(file);
			if (resolved != null && FileSystem.exists(resolved))
			{
				scanFile(resolved);
				return;
			}
			#end
			scanFile(Paths.getSharedPath(file));
		}

		function scanDir(path:String, depth:Int):Void
		{
			if (path == null || timedOut()) return;
			var entries:Array<String> = null;
			try
			{
				if (FileSystem.exists(path) && FileSystem.isDirectory(path))
					entries = FileSystem.readDirectory(path);
			}
			catch (e:Dynamic) {}
			if (entries == null) return;

			var base:String = path.endsWith('/') ? path : path + '/';
			for (entry in entries)
			{
				var full:String = base + entry;
				var lower:String = entry.toLowerCase();
				if (lower == 'events.json')
					scanEventsJson(full);
				else if (lower.endsWith('.lua') || lower.endsWith('.hx'))
					scanFile(full);
				else if (depth > 0)
					scanDir(full, depth - 1);
			}
		}

		#if MODS_ALLOWED
		// 1) scripts/：与 PlayState 的加载范围保持一致（week / global mods / mods 根目录 / 当前 mod）。
		// 首次读盘后正文进 _scriptContentCache，后续歌曲不再重复付 I/O，因此可以放心覆盖所有来源。
		for (dir in Mods.directoriesWithFile(Paths.getSharedPath(), 'scripts/'))
			scanDir(dir, 0);
		trace('[ScriptScan] scripts done: ' + Math.round((haxe.Timer.stamp() - __scanStart) * 1000) + 'ms');

		// 2) 本曲 data/<folder>/：含 changeStage.hx、eventLua.lua、custom_events/、custom_notetypes/
		for (dir in Mods.directoriesWithFile(Paths.getSharedPath(), 'data/$folder/'))
			scanDir(dir, 2);
		trace('[ScriptScan] data done: ' + Math.round((haxe.Timer.stamp() - __scanStart) * 1000) + 'ms');
		#end

		// 3) 舞台与角色脚本
		var stageName:String = song.stage != null && song.stage.length > 0 ? song.stage : 'stage';
		scanResolved('stages/$stageName.lua');
		scanResolved('stages/$stageName.hx');
		for (charName in [song.player1, song.player2, song.gfVersion])
		{
			if (charName == null || charName.length == 0) continue;
			scanResolved('characters/$charName.lua');
			scanResolved('characters/$charName.hx');
		}

		// 4) 本曲事件 / note type 对应的 custom_events、custom_notetypes（可能在 mod 根目录）
		if (song.events != null)
		{
			for (event in song.events)
			{
				if (event == null || event[1] == null) continue;
				var subs:Array<Dynamic> = cast event[1];
				if (subs == null) continue;
				for (sub in subs)
					if (sub != null && sub[0] != null)
						events.set(Std.string(sub[0]), true);
			}
		}
		for (name in events.keys())
		{
			scanResolved('custom_events/$name.lua');
			scanResolved('custom_events/$name.hx');
		}
		trace('[ScriptScan] events done: ' + Math.round((haxe.Timer.stamp() - __scanStart) * 1000) + 'ms');

		var noteTypes:Map<String, Bool> = new Map();
		if (song.notes != null)
		{
			for (section in song.notes)
			{
				if (section == null || section.sectionNotes == null) continue;
				for (note in section.sectionNotes)
				{
					if (note == null || note.length < 4) continue;
					var type:Dynamic = note[3];
					if (note.length > 4 && Std.isOfType(note[4], String)) type = note[4];
					var typeName:String = Std.isOfType(type, String) ? cast type : Note.defaultNoteTypes[Std.int(type)];
					if (typeName != null && typeName.length > 0)
						noteTypes.set(typeName, true);
				}
			}
		}
		for (name in noteTypes.keys())
		{
			scanResolved('custom_notetypes/$name.lua');
			scanResolved('custom_notetypes/$name.hx');
		}
		trace('[ScriptScan] notetypes done: ' + Math.round((haxe.Timer.stamp() - __scanStart) * 1000) + 'ms');

		// 5) 脚本里 addCharacterToList 的角色：先记录名字，startThreads 里统一预加载
		for (name in chars.keys())
		{
			if (timedOut()) break;
			scanResolved('characters/$name.lua');
			scanResolved('characters/$name.hx');
		}

		trace('[ScriptScan] done: ' + Math.round((haxe.Timer.stamp() - __scanStart) * 1000) + 'ms'
			+ (timedOut() ? ' (timed out, remaining assets load in PlayState)' : '')
			+ ' imagesToPrepare=' + imagesToPrepare.length);
	}
	#end

	static var initialThreadCompleted:Bool = true;
	static var dontPreloadDefaultVoices:Bool = false;

	// Haxe 标准库没有 Sys.cpuCount()，这里按平台探测逻辑核心数：
	// Windows 读 NUMBER_OF_PROCESSORS 环境变量；Linux/Android 数 /proc/cpuinfo 的 processor 行；其他保守返回 1。
	static function _getCpuCount():Int
	{
		var count:Int = 1;
		#if windows
		var env:String = Sys.getEnv('NUMBER_OF_PROCESSORS');
		if (env != null)
		{
			var c:Int = Std.parseInt(env);
			if (c > 0) count = c;
		}
		#elseif (linux || android)
		try
		{
			var cpuinfo:String = sys.io.File.getContent('/proc/cpuinfo');
			count = 0;
			for (line in cpuinfo.split('\n'))
				if (StringTools.startsWith(line, 'processor')) count++;
			if (count < 1) count = 1;
		}
		catch (e:Dynamic) {}
		#end
		return count;
	}

	static function _startPool()
	{
		// _startPool() 会被 prepareToSong() / getNextState() / _threadFunc() 各调用一次，
		// 以前每次都 new 一个新池并丢掉旧引用（旧池的线程永远不会被 shutdown），
		// 导致每进一次歌就泄漏两个线程池，玩得越久卡顿越明显。
		// 这里改成复用：池只在 _loaded() 里被 shutdown 并置 null。
		if (threadPool != null)
			return;

		// 使用「Loading Threads」设置（默认 2），限制在 [1, 16] 之间。
		// 老设备/低核 CPU：线程数超过物理核心数反而会饿死主线程（渲染/进度条），
		// 且并行解码会推高内存峰值。这里封顶到 CPU 核数，至少 1 个线程。
		var pref:Int = ClientPrefs.data.loadingThreadCount;
		var threadCount:Int = Std.int(Math.max(1, Math.min(pref < 1 ? 1 : pref, 16)));
		#if sys
		var cpuCount:Int = _getCpuCount();
		if (threadCount > cpuCount)
			threadCount = cpuCount;
		#end
		threadPool = new FixedThreadPool(threadCount);
	}

	public static function prepareToSong()
	{
		if (PlayState.SONG == null)
		{
			imagesToPrepare = [];
			soundsToPrepare = [];
			musicToPrepare = [];
			pauseMusicToPrepare = [];
			songsToPrepare = [];
			loaded = 0;
			loadMax = 0;
			initialThreadCompleted = true;
			isIntrusive = false;
			return;
		}

		_loadStartMs = haxe.Timer.stamp();
		_loadCompleteLogged = false;
		#if sys
		loadTraceInit(PlayState.SONG.song);
		#end

		_startPool();
		imagesToPrepare = [];
		soundsToPrepare = [];
		musicToPrepare = [];
		pauseMusicToPrepare = [];
		songsToPrepare = [];
		atlasQueue = [];
		atlasQueueIdx = 0;
		_atlasQueueBuilt = false;
		cacheDoneCount = 0;
		atlasPlanned = 0;
		skippedImagesTotal = 0;
		skippedImagesDone = 0;
		imageCacheTotal = 0;
		progressDone = 0;
		progressTotal = 0;
		tasksTotal = 0;
		tasksDone = 0;

		// 清空上一次遗留的角色 JSON 缓存，避免新谱面用了旧角色数据
		Character.clearPreloadedJsonCache();

		initialThreadCompleted = false;
		var threadsCompleted:Int = 0;
		var threadsMax:Int = 0;
		function completedThread()
		{
			threadsCompleted++;
			if (threadsCompleted == threadsMax)
			{
				clearInvalids();
				loadTraceD('prepare all done -> startThreads'
					+ ' imgs=' + imagesToPrepare.length
					+ ' sounds=' + soundsToPrepare.length
					+ ' music=' + musicToPrepare.length
					+ ' songs=' + songsToPrepare.length);
				startThreads();
				initialThreadCompleted = true;
			}
		}

		var song:SwagSong = PlayState.SONG;
		var folder:String = Paths.formatToSongPath(Song.loadedSongName);

		// 脚本资源扫描放到加载线程：文件 I/O 慢（冷盘/杀毒扫描）也不会卡住 Freeplay → LoadingState。
		// 扫描结果先存 _scannedImages/_scannedChars，startThreads 里统一合并，避免并发写 imagesToPrepare。
		_scannedImages = [];
		_scannedChars = [];
		_scannedSounds = [];
		_scannedMusic = [];
		#if sys
		if (ClientPrefs.data.scriptAssetPreload)
		{
		threadsMax++;
		threadPool.run(() ->
		{
			#if android
			android.CpuScheduler.applyForLoadingThread();
			#end
			var __scanT0:Float = haxe.Timer.stamp();
			try
			{
				scanScriptAssets(song, folder);
			}
			catch (e:Dynamic)
			{
				trace('[Loading] script asset scan failed: $e');
			}
			trace('[Loading] script asset scan: ' + Math.round((haxe.Timer.stamp() - __scanT0) * 1000) + 'ms');
			completedThread();
		});
		}
		#end

		// 并行化：note skin + note splash + preload.json（任务1）
		threadsMax++;
		threadPool.run(() ->
		{
			#if android
			android.CpuScheduler.applyForLoadingThread();
			#end
			try
			{
				// LOAD NOTE IMAGE
				var noteSkin:String = Note.defaultNoteSkin;
				if (PlayState.SONG.arrowSkin != null && PlayState.SONG.arrowSkin.length > 1)
					noteSkin = PlayState.SONG.arrowSkin;

				var customSkin:String = noteSkin + Note.getNoteSkinPostfix();
				if (Paths.fileExists('images/$customSkin.png', IMAGE))
					noteSkin = customSkin;
				imagesToPrepare.push(noteSkin);
				//

				// LOAD NOTE SPLASH IMAGE
				var noteSplash:String = NoteSplash.defaultNoteSplash;
				if (PlayState.SONG.splashSkin != null && PlayState.SONG.splashSkin.length > 0)
					noteSplash = PlayState.SONG.splashSkin;
				else
					noteSplash += NoteSplash.getSplashSkinPostfix();
				imagesToPrepare.push(noteSplash);

				// 加载preload.json
				var preloadPath:String = Paths.json('$folder/preload');
				var json:Dynamic = null;

				#if MODS_ALLOWED
				var moddyFile:String = Paths.modsJson('$folder/preload');
				if (FileSystem.exists(moddyFile))
					json = Json.parse(File.getContent(moddyFile));
				else
					json = Json.parse(File.getContent(preloadPath));
				#else
				json = Json.parse(Assets.getText(preloadPath));
				#end

				if (json != null)
				{
					var imgs:Array<String> = [];
					var snds:Array<String> = [];
					var mscs:Array<String> = [];
					for (asset in Reflect.fields(json))
					{
						var filters:Int = Reflect.field(json, asset);
						var asset:String = asset.trim();

						if (filters < 0 || StageData.validateVisibility(filters))
						{
							if (asset.startsWith('images/'))
								imgs.push(asset.substr('images/'.length));
							else if (asset.startsWith('sounds/'))
								snds.push(asset.substr('sounds/'.length));
							else if (asset.startsWith('music/'))
								mscs.push(asset.substr('music/'.length));
						}
					}
					prepare(imgs, snds, mscs);
				}
			}
			catch (e:Dynamic)
			{
			}
			completedThread();
		});

		// 并行化：stage数据（任务2）
		threadsMax++;
		threadPool.run(() ->
		{
			#if android
			android.CpuScheduler.applyForLoadingThread();
			#end
			try
			{
				var stageName:String = song.stage;
				if (stageName == null || stageName.length < 1)
					stageName = StageData.vanillaSongStage(folder);

				var stageData:StageFile = StageData.getStageFile(stageName);
				if (stageData != null)
				{
					var imgs:Array<String> = [];
					var snds:Array<String> = [];
					var mscs:Array<String> = [];
					if (stageData.preload != null)
					{
						for (asset in Reflect.fields(stageData.preload))
						{
							var filters:Int = Reflect.field(stageData.preload, asset);
							var asset:String = asset.trim();

							if (filters < 0 || StageData.validateVisibility(filters))
							{
								if (asset.startsWith('images/'))
									imgs.push(asset.substr('images/'.length));
								else if (asset.startsWith('sounds/'))
									snds.push(asset.substr('sounds/'.length));
								else if (asset.startsWith('music/'))
									mscs.push(asset.substr('music/'.length));
							}
						}
					}

					if (stageData.objects != null)
					{
						for (sprite in stageData.objects)
						{
							if (sprite.type == 'sprite' || sprite.type == 'animatedSprite')
								if ((sprite.filters < 0 || StageData.validateVisibility(sprite.filters)) && !imgs.contains(sprite.image))
									imgs.push(sprite.image);
						}
					}
					prepare(imgs, snds, mscs);
				}
			}
			catch (e:Dynamic)
			{
			}
			completedThread();
		});

		// 并行化：player1 + vocals（任务3）
		threadsMax++;
		threadPool.run(() ->
		{
			#if android
			android.CpuScheduler.applyForLoadingThread();
			#end
			try
			{
				var player1:String = song.player1;
				var player2:String = song.player2;
				var gfVersion:String = song.gfVersion;
				var prefixVocals:String = song.needsVoices ? '$folder/Voices' : null;
				if (gfVersion == null)
					gfVersion = 'gf';

				preloadCharacter(player1, prefixVocals);

				// 预加载 Change Character 事件涉及的角色：
				// PlayState 的 eventPushedUnique 会对每条 Change Character 同步 new Character()，
				// 而这些角色常见 4096/8192 的大图集，实测能把 generateSong 卡住 1.7s。
				// 在加载线程里先解码，PlayState 创建时命中缓存，主线程只建精灵。
				if (song.events != null)
				{
					var preloadedEventChars:Map<String, Bool> = new Map();
					for (event in song.events)
					{
						if (event == null || event[1] == null) continue;
						for (i in 0...event[1].length)
						{
							var sub:Dynamic = event[1][i];
							if (sub == null || sub[0] != 'Change Character' || sub[2] == null) continue;
							var charName:String = Std.string(sub[2]);
							if (charName.length == 0 || preloadedEventChars.exists(charName)) continue;
							preloadedEventChars.set(charName, true);
							preloadCharacter(charName, null);
						}
					}
				}

				dontPreloadDefaultVoices = false;
				if (!dontPreloadDefaultVoices && prefixVocals != null)
				{
					if (Paths.fileExists('$prefixVocals-Player.${Paths.SOUND_EXT}', SOUND, false, 'songs')
						&& Paths.fileExists('$prefixVocals-Opponent.${Paths.SOUND_EXT}', SOUND, false, 'songs'))
					{
						songsToPrepare.push('$prefixVocals-Player');
						songsToPrepare.push('$prefixVocals-Opponent');
					}
					else if (Paths.fileExists('$prefixVocals.${Paths.SOUND_EXT}', SOUND, false, 'songs'))
						songsToPrepare.push(prefixVocals);
				}

				songsToPrepare.push('$folder/Inst');

				// 并行化：player2（任务4）
				if (player2 != player1)
				{
					threadsMax++;
					threadPool.run(() ->
					{
						#if android
						android.CpuScheduler.applyForLoadingThread();
						#end
						try
						{
							preloadCharacter(player2, prefixVocals);
						}
						catch (e:Dynamic)
						{
						}
						completedThread();
					});
				}

				// 并行化：gf（任务5）
				if (gfVersion != player2 && gfVersion != player1)
				{
					var stageData:StageFile = StageData.getStageFile(song.stage == null || song.stage.length < 1 ? StageData.vanillaSongStage(folder) : song.stage);
					if (stageData == null || !stageData.hide_girlfriend)
					{
						threadsMax++;
						threadPool.run(() ->
						{
							#if android
							android.CpuScheduler.applyForLoadingThread();
							#end
							try
							{
								preloadCharacter(gfVersion);
							}
							catch (e:Dynamic)
							{
							}
							completedThread();
						});
					}
				}
			}
			catch (e:Dynamic)
			{
			}
			completedThread();
		});

		// 并行化：歌曲音频所在模组探测。
		// 首次进歌 generateSong 会对全部模组逐次 exists 探测音频（冷缓存下可达数秒），
		// 前移到后台线程并写入 PlayState._songAudioModCache，create() 直接命中。
		threadsMax++;
		threadPool.run(() ->
		{
			#if android
			android.CpuScheduler.applyForLoadingThread();
			#end
			try
			{
				var song:SwagSong = PlayState.SONG;
				if (PlayState._songAudioModCache == null) PlayState._songAudioModCache = new Map();
				if (!PlayState._songAudioModCache.exists(song.song))
				{
					var si:String = (song.specialInst != null && song.specialInst.length > 0) ? song.specialInst : null;
					var sv:String = (song.specialVocal != null && song.specialVocal.length > 0) ? song.specialVocal : null;
					// 只判文件存在性，不触发 Sound 缓存，后台线程安全（与 PlayState.modHasSong 判定一致）
					function modHasAudio(mod:String, fileBase:String):Bool
						return FileSystem.exists(Paths.getSongAudioPath(song.song, fileBase, mod));
					function modHasSong(mod:String):Bool
					{
						if (modHasAudio(mod, 'Inst') || modHasAudio(mod, 'Voices')) return true;
						if (si != null && modHasAudio(mod, 'Inst-$si')) return true;
						if (sv != null && modHasAudio(mod, 'Voices-$sv')) return true;
						return false;
					}
					var found:String = '';
					for (mod in Mods.getModDirectories())
						if (modHasSong(mod)) { found = mod; break; }
					PlayState._songAudioModCache.set(song.song, found);
				}
			}
			catch (e:Dynamic) {}
			completedThread();
		});

		// 并行化：预读 PlayState.create() 用到的 Lua/HScript 脚本文件内容（纯 I/O 预读，后台线程安全）。
		// create() 的「HUD+脚本」段会在主线程对每个脚本 new FunkinLua / initHScript 同步读盘 + 编译执行。
		// 后台把文件内容读进 ScriptPreload 缓存后，create() 命中缓存跳过同步读盘（低端机冷 I/O 是大头）。
		threadsMax++;
		threadPool.run(() ->
		{
			#if android
			android.CpuScheduler.applyForLoadingThread();
			#end
			try
			{
				var songName:String = song.song;
				// 预读 scripts/ 全局目录（create() 早期会遍历）
				#if MODS_ALLOWED
				for (luaFolder in Mods.directoriesWithFile(Paths.getSharedPath(), 'scripts/'))
				{
					for (file in Paths.readDirectory(luaFolder))
					{
						var f:String = luaFolder + file;
						#if LUA_ALLOWED
						if (file.toLowerCase().endsWith('.lua')) backend.ScriptPreload.preloadLua(f);
						#end
						#if HSCRIPT_ALLOWED
						if (file.toLowerCase().endsWith('.hx')) backend.ScriptPreload.preloadHScript(f);
						#end
					}
				}
				#end

			// 预读 data/$songName/ 下的 per-song 脚本（custom_events + custom_notetypes + 根目录脚本）
				#if MODS_ALLOWED
				for (dataFolder in Mods.directoriesWithFile(Paths.getSharedPath(), 'data/$songName/'))
				{
					// custom_events 子目录
					var eventsFolder:String = dataFolder + 'custom_events/';
					if (FileSystem.exists(eventsFolder))
						for (file in Paths.readDirectory(eventsFolder))
						{
							var f:String = eventsFolder + file;
							#if LUA_ALLOWED
							if (file.toLowerCase().endsWith('.lua')) backend.ScriptPreload.preloadLua(f);
							#end
							#if HSCRIPT_ALLOWED
							if (file.toLowerCase().endsWith('.hx')) backend.ScriptPreload.preloadHScript(f);
							#end
						}
					// custom_notetypes 子目录
					var typesFolder:String = dataFolder + 'custom_notetypes/';
					if (FileSystem.exists(typesFolder))
						for (file in Paths.readDirectory(typesFolder))
						{
							var f:String = typesFolder + file;
							#if LUA_ALLOWED
							if (file.toLowerCase().endsWith('.lua')) backend.ScriptPreload.preloadLua(f);
							#end
							#if HSCRIPT_ALLOWED
							if (file.toLowerCase().endsWith('.hx')) backend.ScriptPreload.preloadHScript(f);
							#end
						}
					// data/$songName/ 根目录脚本
					for (file in Paths.readDirectory(dataFolder))
					{
						var f:String = dataFolder + file;
						#if LUA_ALLOWED
						if (file.toLowerCase().endsWith('.lua')) backend.ScriptPreload.preloadLua(f);
						#end
						#if HSCRIPT_ALLOWED
						if (file.toLowerCase().endsWith('.hx')) backend.ScriptPreload.preloadHScript(f);
						#end
					}
				}
				#end

				// 预读 stage 脚本（stages/$stage.lua / .hx），解析方式与 startLuasNamed/startHScriptsNamed 一致
				var stageName:String = song.stage;
				if (stageName == null || stageName.length < 1)
					stageName = StageData.vanillaSongStage(folder);
				#if MODS_ALLOWED
				var stageLua:String = Paths.modFolders('stages/$stageName.lua');
				if (!FileSystem.exists(stageLua)) stageLua = Paths.getSharedPath('stages/$stageName.lua');
				if (FileSystem.exists(stageLua)) backend.ScriptPreload.preloadLua(stageLua);
				var stageHx:String = Paths.modFolders('stages/$stageName.hx');
				if (!FileSystem.exists(stageHx)) stageHx = Paths.getSharedPath('stages/$stageName.hx');
				if (FileSystem.exists(stageHx)) backend.ScriptPreload.preloadHScript(stageHx);
				#end
			}
			catch (e:Dynamic) {}
			completedThread();
		});

		// 额外任务：预加载 PlayState.create() 中常用的游戏资源（避免主线程同步阻塞）
		threadsMax++;
		threadPool.run(() ->
		{
			#if android
			android.CpuScheduler.applyForLoadingThread();
			#end
			try
			{
				// 游戏音效（原在 PlayState.create() 中同步加载）
				soundsToPrepare.push('hitsound');
				if (ClientPrefs.data.hitsound != 'none' && ClientPrefs.data.hitsound != null && ClientPrefs.data.hitsound.length > 0)
					soundsToPrepare.push('hitsounds/' + ClientPrefs.data.hitsound);
				if (ClientPrefs.data.ghostTappingMode != 'always')
				{
					soundsToPrepare.push('missnote1');
					soundsToPrepare.push('missnote2');
					soundsToPrepare.push('missnote3');
				}

				// 常用图片
				imagesToPrepare.push('alphabet');

				// 倒计时图片（根据 stageUI 选择正确的变体，stage 数据此时已加载完毕）
				var stageData:StageFile = null;
				try { stageData = StageData.getStageFile(song.stage); } catch(_) {}
				var isPixel:Bool = stageData != null && stageData.isPixelStage == true;
				// 与 PlayState.cacheCountdown 保持一致：stageUI 存在时用自定义变体（uiPrefix/uiPostfix）
				var psStageUI:String = "normal";
				if (stageData != null && stageData.stageUI != null && stageData.stageUI.trim().length > 0)
					psStageUI = stageData.stageUI;
				else if (isPixel)
					psStageUI = "pixel";
				var psUiPrefix:String = "";
				var psUiPostfix:String = "";
				if (psStageUI != "normal")
				{
					psUiPrefix = psStageUI.split("-pixel")[0].trim();
					if (psStageUI == "pixel" || psStageUI.endsWith("-pixel")) psUiPostfix = "-pixel";
				}
				var introImagesArray:Array<String> = switch(psStageUI) {
					case "pixel": ['pixelUI/ready-pixel', 'pixelUI/set-pixel', 'pixelUI/date-pixel'];
					case "normal": ["ready", "set", "go"];
					default: ['${psUiPrefix}UI/ready${psUiPostfix}', '${psUiPrefix}UI/set${psUiPostfix}', '${psUiPrefix}UI/go${psUiPostfix}'];
				}
				var introSoundsSuffix:String = isPixel ? '-pixel' : '';
				for (introImg in introImagesArray)
					imagesToPrepare.push(introImg);
				soundsToPrepare.push('intro3' + introSoundsSuffix);
				soundsToPrepare.push('intro2' + introSoundsSuffix);
				soundsToPrepare.push('intro1' + introSoundsSuffix);
				soundsToPrepare.push('introGo' + introSoundsSuffix);

				// Hold Cover 贴图（原在 PlayState.create() 中同步加载，长条首次命中时会卡一下）
				if (ClientPrefs.data.holdCovers)
				{
					if (NoteHoldCover.isRGBSkin())
						imagesToPrepare.push(NoteHoldCover.getRGBAtlasPath());
					else
						for (c in NoteHoldCover.COVER_COLORS)
							imagesToPrepare.push(NoteHoldCover.getColorAtlasPath(c));
				}

				// Pause 音乐（原在 PlayState.create() 中同步加载，暂停首次打开时会卡）
				var pauseMusicName:String = null;
				if (PauseSubState.songName != null && PauseSubState.songName.length > 0)
					pauseMusicName = Paths.formatToSongPath(PauseSubState.songName); // 与 PauseSubState.getPauseSong() 的 key 保持一致（formatToSongPath 幂等）
				else
				{
					var fmt:String = Paths.formatToSongPath(ClientPrefs.data.pauseMusic);
					if (fmt != 'none') pauseMusicName = fmt;
				}
				if (pauseMusicName != null)
				{
					// 流式开启时只预热 Vorbis 句柄，不把整首 PCM 塞进 currentTrackedSounds；
					// 关闭时保持原行为（整文件解码），PauseSubState 也按同一设置选择加载方式。
					if (ClientPrefs.data.streamSongAudio)
						pauseMusicToPrepare.push(pauseMusicName);
					else
						musicToPrepare.push(pauseMusicName);
				}
			}
			catch (e:Dynamic)
			{
			}
			completedThread();
		});
	}

	public static function clearInvalids()
	{
		clearInvalidFrom(imagesToPrepare, 'images', '.png', IMAGE);
		clearInvalidFrom(soundsToPrepare, 'sounds', '.${Paths.SOUND_EXT}', SOUND);
		clearInvalidFrom(musicToPrepare, 'music', ' .${Paths.SOUND_EXT}', SOUND);
		clearInvalidFrom(songsToPrepare, 'songs', '.${Paths.SOUND_EXT}', SOUND, 'songs');

		for (arr in [imagesToPrepare, soundsToPrepare, musicToPrepare, songsToPrepare])
			while (arr.contains(null))
				arr.remove(null);
	}

	static function clearInvalidFrom(arr:Array<String>, prefix:String, ext:String, type:AssetType, ?parentFolder:String = null)
	{
		for (folder in arr.copy())
		{
			var nam:String = folder.trim();
			if (nam.endsWith('/'))
			{
				for (subfolder in Mods.directoriesWithFile(Paths.getSharedPath(), '$prefix/$nam'))
				{
					for (file in Paths.readDirectory(subfolder))
					{
						if (file.endsWith(ext))
						{
							var toAdd:String = nam + haxe.io.Path.withoutExtension(file);
							if (!arr.contains(toAdd))
								arr.push(toAdd);
						}
					}
				}

				// trace('Folder detected! ' + folder);
			}
		}

		var i:Int = 0;
		while (i < arr.length)
		{
			var member:String = arr[i];
			var myKey = '$prefix/$member$ext';
			if (parentFolder == 'songs')
				myKey = '$member$ext';

			// trace('attempting on $prefix: $myKey');
			var doTrace:Bool = false;
			if (member.endsWith('/') || (!Paths.fileExists(myKey, type, false, parentFolder) && (doTrace = true)))
			{
				arr.remove(member);
				if (doTrace)
					trace('Removed invalid $prefix: $member');
			}
			else
				i++;
		}
	}

	public static function startThreads()
	{
		mutex = new Mutex();

		// 流式播放开启时，加载界面不再整首预解码 Inst / Voices：
		// 由 PlayState 在开唱时按缓冲边解码边播，否则这里会先把整首 PCM 解进内存，抵消流式收益。
		// 在计算 loadMax 之前清空，保证进度条计数与实际调度任务一致。
		var skippedSongAudio:Int = 0;
		if (ClientPrefs.data.streamSongAudio)
		{
			skippedSongAudio = songsToPrepare.length;
			songsToPrepare = [];
		}

		// 合并脚本扫描结果：此时所有 prepare 线程都已完成，主线程操作列表是安全的。
		for (img in _scannedImages)
			if (!imagesToPrepare.contains(img))
				imagesToPrepare.push(img);
		for (char in _scannedChars)
		{
			try
			{
				preloadCharacter(char, null);
			}
			catch (e:Dynamic)
			{
				trace('[Loading] failed to preload scanned character "$char": $e');
			}
		}
		for (sound in _scannedSounds)
			if (!soundsToPrepare.contains(sound))
				soundsToPrepare.push(sound);
		for (m in _scannedMusic)
			if (!musicToPrepare.contains(m))
				musicToPrepare.push(m);
		_scannedImages = [];
		_scannedChars = [];
		_scannedSounds = [];
		_scannedMusic = [];

		// 去重：避免同一资源被多个来源重复加入，导致重复解码 / 多线程同时 Sound.fromFile
		imagesToPrepare = dedupeStrings(imagesToPrepare);
		soundsToPrepare = dedupeStrings(soundsToPrepare);
		musicToPrepare = dedupeStrings(musicToPrepare);
		pauseMusicToPrepare = dedupeStrings(pauseMusicToPrepare);
		// 脚本扫描到的同名 music 若已按流式预热，就从整文件队列移除，避免重复解码
		for (pm in pauseMusicToPrepare)
			musicToPrepare.remove(pm);
		songsToPrepare = dedupeStrings(songsToPrepare);

		// 已在缓存里的图片无需解码/上传，从进度分母中剔除，避免最后几下瞬间跳满
		skippedImagesTotal = 0;
		for (img in imagesToPrepare)
			if (img != null && img.length > 0 && isImageAlreadyCached(img))
				skippedImagesTotal++;
		imageCacheTotal = imagesToPrepare.length - skippedImagesTotal;
		if (imageCacheTotal < 0) imageCacheTotal = 0;
		skippedImagesDone = 0;
		cacheDoneCount = 0;

		// 进度分母包含图集帧构建阶段，一开始就算进去，避免中途倒退。
		// 队列也在这里一次性定稿：如果等到 checkLoaded() 再按缓存状态重建，
		// 缓存失效会让实际队列长度和分母不一致（日志里出现过 planned=14 / built=15）。
		atlasPlanned = 0;
		atlasQueue = [];
		for (img in imagesToPrepare)
			if (img != null && img.length > 0 && Paths.sparrowXmlExists(img) && !isSparrowAtlasCached(img))
			{
				atlasPlanned++;
				atlasQueue.push(img);
			}

		loadMax = imageCacheTotal + soundsToPrepare.length + musicToPrepare.length
			+ pauseMusicToPrepare.length + songsToPrepare.length;
		loaded = 0;
		// 完成判定只看真正投递出去的任务，缓存命中的图片任务也算任务（它们也要返回）。
		tasksTotal = imagesToPrepare.length + soundsToPrepare.length + musicToPrepare.length
			+ pauseMusicToPrepare.length + songsToPrepare.length;
		tasksDone = 0;

		trace('[Loading] stream=' + ClientPrefs.data.streamSongAudio
			+ ' skipSongAudio=' + skippedSongAudio
			+ ' images=' + imagesToPrepare.length
			+ ' sounds=' + soundsToPrepare.length
			+ ' music=' + musicToPrepare.length
			+ ' pauseMusic=' + pauseMusicToPrepare.length);
		loadTraceD('COUNTS images=' + imagesToPrepare.length
			+ ' skippedCached=' + skippedImagesTotal
			+ ' imageCacheTotal=' + imageCacheTotal
			+ ' sounds=' + soundsToPrepare.length
			+ ' music=' + musicToPrepare.length
			+ ' pauseMusic=' + pauseMusicToPrepare.length
			+ ' songs=' + songsToPrepare.length
			+ ' atlasPlanned=' + atlasPlanned
			+ ' loadMax=' + loadMax
			+ ' totalTasks=' + tasksTotal);
		loadTraceD('SKIPPED_IMAGES ' + imagesToPrepare.filter(img -> isImageAlreadyCached(img)).join(','));
		loadTraceD('DECODE_IMAGES ' + imagesToPrepare.filter(img -> !isImageAlreadyCached(img)).join(','));
		loadTraceD('ATLAS_IMAGES ' + imagesToPrepare.filter(img -> Paths.sparrowXmlExists(img) && !isSparrowAtlasCached(img)).join(','));

		// then start threads
		_threadFunc();
	}

	static function _threadFunc()
	{
		_startPool();
		for (sound in soundsToPrepare)
			initThread(() -> preloadSound('sounds/$sound'), 'sound $sound');
		for (music in musicToPrepare)
			initThread(() -> preloadSound('music/$music'), 'music $music');
		// 暂停音乐：流式开启时只 open + 建 AudioBuffer（不开整文件 PCM），失败静默，
		// 交给 PauseSubState 打开时自己回退；关闭时保持原整文件解码。
		for (music in pauseMusicToPrepare)
			initThread(() -> {
				if (ClientPrefs.data.streamSongAudio)
					Paths.prewarmMusicStream(music);
				else
					preloadSound('music/$music');
				return true;
			}, 'pauseMusic $music');
		for (song in songsToPrepare)
			initThread(() -> preloadSound(song, 'songs', true, false), 'song $song');

		// for images, they get to have their own thread
		for (image in imagesToPrepare)
		{
			// 缓存命中标记与 loaded/tasksDone 在同一把锁里更新，避免中间帧出现负数进度再瞬跳
			var skipFlag = { value: false };
			initThread(() -> preloadGraphic(image, skipFlag), 'image $image', skipFlag);
		}
	}

	static function initThread(func:Void->Dynamic, traceData:String, ?skipFlag:{value:Bool})
	{
		#if debug
		var threadSchedule = Sys.time();
		#end
		threadPool.run(() ->
		{
			#if android
			// 加载线程与主线程优先级分开处理：普通优先级，避免抢主线程；BIG_CORES 下继承大核 mask。
			android.CpuScheduler.applyForLoadingThread();
			#end
			#if debug
			var threadStart = Sys.time();
			trace('$traceData took ${threadStart - threadSchedule}s to start preloading');
			#end

			var taskFailReason:String = '';
			try
			{
				var taskResult:Dynamic = func();
				if (taskResult == null)
				{
					taskFailReason = 'null result';
					trace('ERROR! fail on preloading $traceData ');
				}
				#if debug
				else
				{
					var diff = Sys.time() - threadStart;
					trace('finished preloading $traceData in ${diff}s');
				}
				#end
			}
			catch (e:Dynamic)
			{
				taskFailReason = 'EXCEPTION ' + Std.string(e);
				// 图片任务若连 preloadGraphic 的 catch 都没接住，也要结掉主线程 cache 计数，
				// 否则真实进度会永远停在 100% 以下
				if (traceData.startsWith('image ')) markImageCacheDone();
				trace('ERROR! fail on preloading $traceData: $e');
			}
			// 2026-11-20 修复：loaded 由线程池多 worker 并发 ++（read-modify-write，非原子）。
			// 之前锁被注释掉，丢失更新会让 loaded 永远追不上 loadMax，sparrow 图集队列
			// 永不构建，进游戏后相关贴图缺失。与 preloadSound 等共用同一把 mutex。
			mutex.acquire();
			loaded++;
			tasksDone++;
			if (skipFlag != null && skipFlag.value)
				skippedImagesDone++;
			mutex.release();
			if (taskFailReason.length > 0)
				loadTraceD('TASK FAILED ' + traceData + ' ' + taskFailReason);
		});
	}

	inline private static function preloadCharacter(char:String, ?prefixVocals:String)
	{
		try
		{
			var path:String = Paths.getPath('characters/$char.json', TEXT);
			#if MODS_ALLOWED
			var character:Dynamic = Json.parse(File.getContent(path));
			#else
			var character:Dynamic = Json.parse(Assets.getText(path));
			#end

			// 把已解析的角色 JSON 缓存起来，让 Character.changeCharacter() 在主线程直接命中，
			// 省掉重复的 File.getContent + Json.parse 同步开销
			if (character != null)
				Character._preloadedJsonCache.set(char, character);

			var isAnimateAtlas:Bool = false;
			var img:String = character.image;
			img = img.trim();
			#if flxanimate
			var animToFind:String = Paths.getPath('images/$img/Animation.json', TEXT);
			if (#if MODS_ALLOWED FileSystem.exists(animToFind) || #end Assets.exists(animToFind))
				isAnimateAtlas = true;
			#end

			if (!isAnimateAtlas)
			{
				var split:Array<String> = img.split(',');
				for (file in split)
				{
					var trimmed:String = file.trim();
					prepareMutex.acquire();
					if (!imagesToPrepare.contains(trimmed))
						imagesToPrepare.push(trimmed);
					prepareMutex.release();
				}
			}
			#if flxanimate
			else
			{
				for (i in 0...10)
				{
					var st:String = '$i';
					if (i == 0)
						st = '';

					if (Paths.fileExists('images/$img/spritemap$st.png', IMAGE))
					{
						// trace('found Sprite PNG');
						imagesToPrepare.push('$img/spritemap$st');
						break;
					}
				}
			}
			#end

			if (prefixVocals != null && character.vocals_file != null && character.vocals_file.length > 0)
			{
				songsToPrepare.push(prefixVocals + "-" + character.vocals_file);
				if (char == PlayState.SONG.player1)
					dontPreloadDefaultVoices = true;
			}
		}
		catch (e:haxe.Exception)
		{
			trace(e.details());
		}
	}

	// thread safe sound loader
	static function preloadSound(key:String, ?path:String, ?modsAllowed:Bool = true, ?beepOnNull:Bool = true):Null<Sound>
	{
		var file:String = Paths.getPath(LanguageBasic.getFileTranslation(key) + '.${Paths.SOUND_EXT}', SOUND, path, modsAllowed);

		// trace('precaching sound: $file');
		soundMutex.acquire();
		try
		{
			if (!Paths.currentTrackedSounds.exists(file))
			{
				if (#if sys FileSystem.exists(file) || #end OpenFlAssets.exists(file, SOUND))
				{
					var __sndT0:Float = haxe.Timer.stamp();
					#if sys pushDecode('sound:' + key); #end
					var sound:Sound = #if sys Sound.fromFile(file) #else OpenFlAssets.getSound(file, false) #end;
					var __sndMs:Int = Math.round((haxe.Timer.stamp() - __sndT0) * 1000);
					#if sys popDecode('sound:' + key, __sndMs); #end
					if (__sndMs >= 50)
						trace('[Loading] sound slow: $key ${__sndMs}ms');
					mutex.acquire();
					Paths.currentTrackedSounds.set(file, sound);
					mutex.release();
				}
				else if (beepOnNull)
				{
					soundMutex.release();
					trace('SOUND NOT FOUND: $key, PATH: $path');
					FlxG.log.error('SOUND NOT FOUND: $key, PATH: $path');
					return FlxAssets.getSound('flixel/sounds/beep');
				}
			}
		}
		catch (e:Dynamic)
		{
			soundMutex.release();
			trace('[Loading] sound load failed: $key ($e)');
			return beepOnNull ? FlxAssets.getSound('flixel/sounds/beep') : null;
		}
		soundMutex.release();
		mutex.acquire();
		Paths.localTrackedAssets.push(file);
		mutex.release();

		return Paths.currentTrackedSounds.get(file);
	}

	@:access(flixel.system.frontEnds.BitmapFrontEnd._cache)
	static function preloadGraphic(key:String, ?skipFlag:{value:Bool}):Null<BitmapData>
	{
		try
		{
			var requestKey:String = imageRequestKey(key);

			// 双重缓存检查：
			// 1. Paths.currentTrackedAssets — 常规资源缓存（被 clearStoredMemory 清空）
			// 2. FlxG.bitmap._cache — 底层 flixel bitmap 缓存（可能仍然保留，即使 currentTrackedAssets 已清）
			// vanilla 角色图集等资源在主菜单加载过，FlxG.bitmap._cache 里还留着，
			// 跳过它们的 BitmapData.fromFile 能省掉大量重复解码时间。
			if (Paths.currentTrackedAssets.exists(requestKey))
			{
				if (skipFlag != null) skipFlag.value = true; else markImageSkipped();
				return Paths.currentTrackedAssets.get(requestKey).bitmap;
			}

			if (FlxG.bitmap._cache.exists(requestKey))
			{
				// 已经在 FlxG.bitmap._cache 里，跳过解码。把 FlxGraphic 登记到 currentTrackedAssets
				// 以便后续 checkLoaded 和 PlayState 直接命中，避免重复缓存校验。
				var cachedGraphic:FlxGraphic = FlxG.bitmap._cache.get(requestKey);
				if (cachedGraphic != null)
				{
					Paths.currentTrackedAssets.set(requestKey, cachedGraphic);
					Paths.trackLocalAsset(requestKey);
					if (skipFlag != null) skipFlag.value = true; else markImageSkipped();
					return cachedGraphic.bitmap;
				}
			}

			var file:String = Paths.getPath(requestKey, IMAGE);

			// ===== 预解码缓存命中路径 =====
			// 用户通过"预解码图集"工具提前把 RGBA 像素 zlib 压缩存盘；
			// 这里用 hxcpp 原生 inflate 批量解压 + ImageBuffer 直构造，跳过 ndll 的 libpng 逐行解码。
			// 任何失败都静默回退到下方原生解码，绝不让缓存问题导致花屏或崩溃。
			#if sys
			if (ClientPrefs.data.usePredecodedCache && backend.PredecodeCache.hasValidCache(requestKey, file))
			{
				var cached = backend.PredecodeCache.load(requestKey, file);
				if (cached != null)
				{
					try
					{
						// RGBA32：缓存里存的就是 PIL 导出的 R,G,B,A 顺序
						var buf = new lime.graphics.ImageBuffer(new lime.utils.UInt8Array(cached.data), cached.width, cached.height, 32, lime.graphics.PixelFormat.RGBA32);
						var img = new lime.graphics.Image(buf);
						var bmp:BitmapData = BitmapData.fromImage(img);
						if (bmp != null)
						{
							mutex.acquire();
							requestedBitmaps.set(file, bmp);
							originalBitmapKeys.set(file, requestKey);
							mutex.release();
							loadTraceD('PREDEC HIT ' + key + ' ' + cached.width + 'x' + cached.height);
							return bmp;
						}
					}
					catch (e:Dynamic)
					{
						loadTraceD('PREDEC FAIL ' + key + ' ' + e + ' -> fallback');
					}
				}
			}
			#end

			if (#if sys FileSystem.exists(file) || #end OpenFlAssets.exists(file, IMAGE))
			{
			#if sys
			var __decodeT0:Float = haxe.Timer.stamp();
			pushDecode(key);
			var bitmap:BitmapData = null;
			try
			{
				bitmap = BitmapData.fromFile(file);
			}
			catch (__e:Dynamic)
			{
				popDecode(key);
				throw __e;
			}
			var __decodeMs:Int = Math.round((haxe.Timer.stamp() - __decodeT0) * 1000);
			popDecode(key, __decodeMs);
			var __huge:Bool = bitmap != null && (bitmap.width >= 4096 || bitmap.height >= 4096);
			if (__decodeMs >= 80 || __huge)
				loadTraceD('IMG HEAVY ' + key
					+ ' ' + (bitmap != null ? bitmap.width + 'x' + bitmap.height : 'null')
					+ ' ' + __decodeMs + 'ms');
			if (__decodeMs >= 80)
				trace('[Loading] image slow: $key ${__decodeMs}ms');
			if (__huge)
				trace('[Loading] texture huge: $key ${__decodeMs}ms');
			#else
			var bitmap:BitmapData = OpenFlAssets.getBitmapData(file, false);
			#end

				mutex.acquire();
				requestedBitmaps.set(file, bitmap);
				originalBitmapKeys.set(file, requestKey);
				mutex.release();
				return bitmap;
			}
			else
			{
				markImageCacheDone();
				loadTraceD('IMG MISSING ' + key + ' file=' + file);
				trace('no such image $key exists');
			}
		}
		catch (e:haxe.Exception)
		{
			markImageCacheDone();
			loadTraceD('IMG FAIL ' + key + ' ' + e.message);
			trace('ERROR! fail on preloading image $key');
		}

		return null;
	}
}

package;

import debug.FPSCounter;
import debug.GameLogDisplay;
import flixel.FlxGame;
import openfl.Lib;
import openfl.display.Sprite;
import openfl.events.Event;
import openfl.display.StageScaleMode;
import openfl.display.StageQuality;
import lime.app.Application;
import flixel.system.FlxSplash;
import states.TitleState;
import states.FirstLaunchState;
#if android
import states.integrity.IntegrityWarningState;
#end
import states.LogoState;
import states.EnhancedFlixelState;
import states.FreeplayState;
import states.CommandLineLaunchState;
#if HSCRIPT_ALLOWED
import crowplexus.iris.Iris;
import psychlua.HScript.HScriptInfos;
#end
import mobile.backend.MobileScaleMode;
import openfl.events.KeyboardEvent;
import lime.system.System as LimeSystem;
import openfl.system.System;
import Sys;
import backend.Paths;
#if android
import backend.integrity.AppIntegrity;
#end
#if (linux || mac)
import lime.graphics.Image;
#end
#if COPYSTATE_ALLOWED
import states.CopyState;
#end
import backend.Highscore;
import flixel.tweens.FlxTween;
import flixel.tweens.FlxEase;
import backend.ClientPrefs;
#if desktop
import backend.PseudoTitleBar;
#end
import openfl.ui.Keyboard;

// NATIVE API STUFF, YOU CAN IGNORE THIS AND SCROLL //
#if (linux && !debug)
@:cppInclude('./external/gamemode_client.h')
@:cppFileCode('#define GAMEMODE_AUTO')
#end
// iOS: liblime.a 要 mbedTLS 2.x 的 *_ret 符号，libhxcpp 带的是 3.6.7（已移除）。
// 该头文件用 TARGET_OS_IPHONE 守卫，非 iOS 平台展开为空，不影响其它平台。
#if ios
@:cppInclude('./external/mbedtls_compat.h')
#end
// // // // // // // // //
class Main extends Sprite
{
	public static final game = {
		width: 1280, // WINDOW width
		height: 720, // WINDOW height
		initialState: LogoState, // initial game state (实际在 new FlxGame 时按 splashMode 决定)
		framerate: 60, // default framerate
		skipSplash: true, // if the default flixel splash screen should be skipped (实际按 splashMode 决定)
		startFullscreen: false // if the game should start at fullscreen mode
	};

	/**
	 * 首次设置完成后应该进入的启动画面。
	 * Flixel 内置 splash 不能再由 FlxGame 的 skipSplash 控制（游戏已经启动过），
	 * 所以这里手动用 FlxSplash 补上，保证顺序仍是：首次设置 → 完整性提示 → logo。
	 */
	public static function createPostFirstLaunchState():flixel.FlxState
	{
		return switch (ClientPrefs.data.splashMode)
		{
			case 'Flixel': new FlxSplash(() -> new TitleState());
			case 'Flixel+': new EnhancedFlixelState();
			case 'None': new TitleState();
			default: new LogoState();
		};
	}

	public static var fpsLayer:Sprite;
	public static var fpsVar:FPSCounter;
	public static var gameLogVar:GameLogDisplay;
	#if desktop
	public static var titleBar:PseudoTitleBar;
	#end

	/** 强制隐藏 FPS 计数器（如进入制谱器时临时隐藏，不受 showFPS 设置与窗口缩放影响）。
	 * 设为 false 或调用 updateFPSCounterVisibility 可恢复。 */
	public static var forceHideFPS:Bool = false;

	/** 命令行直启参数（由 parseCommandLineArgs 填充）；为 null 时走正常启动流程 */
	public static var commandLineLaunch:CommandLineLaunch = null;

	public static final platform:String = #if mobile "Phones" #else "PCs" #end;

	#if (cpp && windows && !mobile)
	private static var isAdminCached:Bool = false;
	#end

	// Background volume control variables
	private var backgroundVolumeTween:FlxTween;
	private var originalVolume:Float = 1.0;
	private var isInBackground:Bool = false;

	// You can pretty much ignore everything from here on - your code should go in your states.

	public static function main():Void
	{
		Lib.current.addChild(new Main());
		applyGarbageCollectorSetting();
	}

	// 根据设置决定是否启用原生GC（cpp.NativeGc / hl.Gc）。
	// 关闭原生GC可减少周期性GC停顿导致的掉帧；启动时与设置变更时调用，立即生效。
	public static function applyGarbageCollectorSetting():Void
	{
		var enabled:Bool = (ClientPrefs.data != null) && ClientPrefs.data.garbageCollectorEnabled;
		#if cpp
		cpp.NativeGc.enable(enabled);
		#elseif hl
		hl.Gc.enable(enabled);
		#end
	}

	// 桌面端 GC 软上限：HXCPP_GC_BIG_BLOCKS 已解除 hxcpp 约 2GiB 的 block heap 硬顶，
	// 这里再加一道 6GiB 预留内存（对应任务管理器/调试面板的 TASK MEM）监控，
	// 超过时完整回收一次并提示，避免内存无限膨胀。
	#if (debug && cpp && desktop && !mobile)
	// 注意：必须用浮点字面量。6*1024*1024*1024 会按 Int32 计算溢出成负数，
	// 导致任何内存值都被误判为“超过上限”。
	private static inline var GC_SOFT_LIMIT_BYTES:Float = 6.0 * 1024 * 1024 * 1024;
	private static var gcGuardLastCheck:Float = 0;
	private static var gcGuardWarned:Bool = false;
	#end

	#if (debug && cpp && desktop && !mobile)
	/** 每 2 秒检查一次 GC 预留内存。软上限不是硬截断：hxcpp 没有运行时 max-heap 参数。 */
	private static function checkGcMemorySoftLimit():Void
	{
		var now = haxe.Timer.stamp();
		if (now - gcGuardLastCheck < 2.0) return;
		gcGuardLastCheck = now;

		var reserved = cpp.vm.Gc.memInfo64(cpp.vm.Gc.MEM_INFO_RESERVED);
		if (reserved < GC_SOFT_LIMIT_BYTES)
		{
			if (gcGuardWarned)
			{
				gcGuardWarned = false;
				trace('[GC] 预留内存已回落到 ${Math.round(reserved / 1048576)} MB，软上限告警解除。');
			}
			return;
		}

		// 只在跨过阈值的那一次回收并打印，避免每 2 秒刷屏。
		if (gcGuardWarned) return;
		gcGuardWarned = true;

		cpp.vm.Gc.run(true);
		var msg = '[GC] 预留内存 ${Math.round(reserved / 1048576)} MB 超过 6 GiB 软上限，已触发完整回收。';
		trace(msg);
		if (gameLogVar != null) gameLogVar.addLogDebug(msg);
	}
	#end

	#if (debug && cpp && desktop && !mobile)
	@:native("__hxcpp_gc_census")
	private static extern function gcCensusNative():Array<Dynamic>;

	/** F9 触发：打印占内存最多的对象类型（内部会先做一次 full GC）。 */
	private static function dumpGcCensus():Void
	{
		trace('[CENSUS] 正在普查堆对象（会触发一次完整 GC，卡顿属正常）...');
		var rows:Array<Dynamic> = gcCensusNative();
		if (rows == null)
		{
			trace('[CENSUS] 返回 null');
			return;
		}
		var total:Float = 0;
		for (r in rows) total += r.bytes;
		trace('[CENSUS] 类型数=${rows.length} 合计=${Math.round(total / 1048576)}MB');
		var n:Int = rows.length < 25 ? rows.length : 25;
		for (i in 0...n)
		{
			var r = rows[i];
			trace('[CENSUS] ${i + 1}. ${r.name} : count=${r.count} bytes=${Math.round(r.bytes / 1048576)}MB');
		}
	}
	#end

	// 卡顿探针：判定长帧是否由 GC 造成。
	// MEM_INFO_USAGE 只在 GC 结束时被重写（Immix.cpp:5826 mTotalAfterLastCollect = MemUsage()），
	// 所以它跨过一次 GC 后必然突变；MEM_INFO_RESERVED 在 GC 前后保持不变（只回收不释放 block）。
	// 若长帧伴随 usage 下降 → GC 主导；若 usage 纹丝不动 → 与 GC 无关，去查渲染/IO/线程。
	#if (debug && cpp && desktop && !mobile)
	private static var stutterPrevTime:Float = 0;
	private static var stutterPrevUsage:Float = -1;
	private static inline var STUTTER_MS:Float = 25.0;
	private static var stutterLogCount:Int = 0;
	private static inline var STUTTER_LOG_CAP:Int = 2000; // 只防无限刷屏，不再早早截断

	private static function probeStutter():Void
	{
		var now = haxe.Timer.stamp();
		var usage = cpp.vm.Gc.memInfo64(cpp.vm.Gc.MEM_INFO_USAGE);
		if (stutterPrevUsage < 0)
		{
			stutterPrevTime = now;
			stutterPrevUsage = usage;
			return;
		}

		var frameMs = (now - stutterPrevTime) * 1000;
		stutterPrevTime = now;
		var usageDeltaMB = (usage - stutterPrevUsage) / 1048576;
		stutterPrevUsage = usage;

		if (frameMs < STUTTER_MS) return;
		if (stutterLogCount >= STUTTER_LOG_CAP)
		{
			if (stutterLogCount == STUTTER_LOG_CAP)
			{
				stutterLogCount++;
				trace('[STUTTER] 已达 $STUTTER_LOG_CAP 条上限，后续不再打印（卡顿仍在继续）');
			}
			return;
		}
		stutterLogCount++;

		var verdict = usageDeltaMB < -0.5 ? "GC-RELATED" : "NOT-GC";
		var st = flixel.FlxG.state;
		var stateName = st != null ? Type.getClassName(Type.getClass(st)) : "null";
		trace('[STUTTER] ${Math.round(frameMs)}ms $verdict usageDelta=${Math.round(usageDeltaMB * 10) / 10}MB state=$stateName');
	}
	#end

	public static var originalHaxeTrace:Dynamic->?haxe.PosInfos->Void = null;

	public static function shouldLogToConsole():Bool
	{
		#if debug
		return true;
		#else
		return ClientPrefs.data != null && ClientPrefs.data.enableConsoleLog;
		#end
	}

	public static function hookConsoleLog():Void
	{
		if (originalHaxeTrace != null) return;
		originalHaxeTrace = haxe.Log.trace;
		haxe.Log.trace = function(v:Dynamic, ?pos:haxe.PosInfos):Void
		{
			if (shouldLogToConsole() && originalHaxeTrace != null)
			{
				originalHaxeTrace(v, pos);
			}
		};
	}

	#if android
	/**
	 *  从系统文件选择器等外部 Activity 返回时，Android 会重建 Surface，
	 *  窗口刷新率被退回 project.xml 的默认 60，高刷设置就失效了。
	 *  回到前台时按用户设置重新钉一次帧率。
	 */
	function applyFramerateOnResume():Void
	{
		if (ClientPrefs.data == null || FlxG.stage == null)
			return;
		var fps:Int = ClientPrefs.data.framerate;
		if (fps <= 0)
			return;
		FlxG.stage.window.frameRate = fps;
		// 回前台时必须同步 Flixel 的 update/draw，
		// 否则窗口按高刷推进、逻辑/绘制还停在旧帧率，会出现节奏断层。
		FlxG.updateFramerate = fps;
		FlxG.drawFramerate = fps;
	}
	#end

	public function new()
	{
		super();
		// 尽早劫持日志输出，避免 debug 编译以外时污染终端
		hookConsoleLog();

		// 解析命令行直启参数（--mod / --week / --song / --diff 或位置参数）
		parseCommandLineArgs();

		#if mobile
		#if android
		StorageUtil.requestPermissions();
		#end
		Sys.setCwd(StorageUtil.getStorageDirectory());
		#if android
		// 按用户选择初始化用户数据根目录，并安装 Java 层崩溃上报
		StorageUtil.ensureStorageRoot();
		MobileUtil.installCrashHandler(StorageUtil.getExternalStorageDirectory() + 'logs');
		#end
		#end
		backend.CrashHandler.init();

		#if (cpp && windows)
		backend.Native.fixScaling();
		#end

		#if (cpp && windows && !mobile)
		// 尽早把原生标题栏切成深色，避免启动时闪出浅色标题栏
		applyDarkTitleBar();
		// 窗口尚未真正显示/合成时 DWM 属性可能被忽略，首次真正绘制后再应用一次
		if (Lib.application.window != null)
		{
			Lib.application.window.onRender.add(function(_) {
				applyDarkTitleBar();
			}, true);
		}
		#end

		#if VIDEOS_ALLOWED
		hxvlc.util.Handle.init(#if (hxvlc >= "1.8.0") ['--no-lua'] #end);
		#end

		#if LUA_ALLOWED
		Mods.pushGlobalMods();
		#end
		Mods.loadTopMod();

		FlxG.save.bind('funkin', CoolUtil.getSavePath());

		#if desktop
		// Apply the borderless flag before the FlxGame is created, so the
		// native title bar does not flash during startup.
		if (FlxG.save.data != null && Reflect.field(FlxG.save.data, 'borderless') == true)
			PseudoTitleBar.applyStartupBorderless(true);
		#end

		#if HSCRIPT_ALLOWED
		Iris.warn = function(x, ?pos:haxe.PosInfos)
		{
			Iris.logLevel(WARN, x, pos);
			var newPos:HScriptInfos = cast pos;
			if (newPos.showLine == null)
				newPos.showLine = true;
			var msgInfo:String = (newPos.funcName != null ? '(${newPos.funcName}) - ' : '') + '${newPos.fileName}:';
			#if LUA_ALLOWED
			if (newPos.isLua == true)
			{
				msgInfo += 'HScript:';
				newPos.showLine = false;
			}
			#end
			if (newPos.showLine == true)
			{
				msgInfo += '${newPos.lineNumber}:';
			}
			msgInfo += ' $x';
			if (PlayState.instance != null)
				PlayState.instance.addTextToDebug('WARNING: $msgInfo', FlxColor.YELLOW);
		}
		Iris.error = function(x, ?pos:haxe.PosInfos)
		{
			Iris.logLevel(ERROR, x, pos);
			var newPos:HScriptInfos = cast pos;
			if (newPos.showLine == null)
				newPos.showLine = true;
			var msgInfo:String = (newPos.funcName != null ? '(${newPos.funcName}) - ' : '') + '${newPos.fileName}:';
			#if LUA_ALLOWED
			if (newPos.isLua == true)
			{
				msgInfo += 'HScript:';
				newPos.showLine = false;
			}
			#end
			if (newPos.showLine == true)
			{
				msgInfo += '${newPos.lineNumber}:';
			}
			msgInfo += ' $x';
			if (PlayState.instance != null)
				PlayState.instance.addTextToDebug('ERROR: $msgInfo', FlxColor.RED);
		}
		Iris.fatal = function(x, ?pos:haxe.PosInfos)
		{
			Iris.logLevel(FATAL, x, pos);
			var newPos:HScriptInfos = cast pos;
			if (newPos.showLine == null)
				newPos.showLine = true;
			var msgInfo:String = (newPos.funcName != null ? '(${newPos.funcName}) - ' : '') + '${newPos.fileName}:';
			#if LUA_ALLOWED
			if (newPos.isLua == true)
			{
				msgInfo += 'HScript:';
				newPos.showLine = false;
			}
			#end
			if (newPos.showLine == true)
			{
				msgInfo += '${newPos.lineNumber}:';
			}
			msgInfo += ' $x';
			if (PlayState.instance != null)
				PlayState.instance.addTextToDebug('FATAL: $msgInfo', 0xFFBB0000);
		}
		#end

		#if LUA_ALLOWED Lua.set_callbacks_function(cpp.Callable.fromStaticFunction(psychlua.CallbackHandler.call)); #end
		Controls.instance = new Controls();
		ClientPrefs.loadDefaultKeys();
		
		// 1. 先绑定 FlxG.save，读取 soundTrayStyle 等需要提前知道的设置
		FlxG.save.bind('funkin', CoolUtil.getSavePath());
		if (Reflect.hasField(FlxG.save.data, 'soundTrayStyle')) {
			ClientPrefs.data.soundTrayStyle = FlxG.save.data.soundTrayStyle;
		}
		
		#if ACHIEVEMENTS_ALLOWED Achievements.load(); #end
		#if mobile
		FlxG.signals.postGameStart.addOnce(() ->
		{
			FlxG.scaleMode = new MobileScaleMode();
		});
		#end
		
		// 2. 游戏启动后再加载完整设置（此时 FlxG 已完全初始化，loadPrefs 内的
		//    FlxG.sound / Controls.instance 均可用）。注意：不能在 Main.new() 内同步调用
		//    loadPrefs()，否则此刻 FlxG.sound 等为 null 会崩溃。
		FlxG.signals.postGameStart.addOnce(() ->
		{
			ClientPrefs.loadPrefs();
			// 完整性提示有可能比 Main 末尾的 Language.load() 更早创建，
			// 这里先把玩家保存的语言载入，保证提示文案不是默认英文。
			Language.load();
			#if android
			// CPU 调度必须在设置加载后应用；切后台再回来时系统可能重置优先级/mask，故重新应用。
			android.CpuScheduler.apply();
			FlxG.signals.focusGained.add(function() android.CpuScheduler.apply());
			FlxG.signals.focusLost.add(function() android.CpuScheduler.restore());
			#end
			#if desktop
			PseudoTitleBar.applySettings();
			#end
			// 加载完设置后再按保存值启用/关闭原生GC
			applyGarbageCollectorSetting();

			#if android
			// 非首次启动：语言和设置已就绪，此时再切入完整性提示。
			// CopyState 会在资源复制完成后自行切入，这里跳过，避免打断复制流程。
			if (IntegrityWarningState.pendingState != null)
			{
				var canSwitch:Bool = true;
				#if COPYSTATE_ALLOWED
				if (IntegrityWarningState.pendingState is CopyState)
					canSwitch = false;
				#end
				if (canSwitch)
				{
					FlxTransitionableState.skipNextTransIn = false;
					FlxTransitionableState.skipNextTransOut = false;
					MusicBeatState.switchState(new IntegrityWarningState(null));
				}
			}
			#end
		});

		// 启动开屏模式: 'Kathy' = 自定义 Logo 开屏, 'Flixel' = Flixel 自带 splash, 'None' = 直接进游戏
		// 此时尚未 loadPrefs，直接读取已 bind 的 FlxG.save.data（桌面走此分支，移动端走 CopyState 分支）
		var splashMode:String = Reflect.field(FlxG.save.data, 'splashMode');
		if (splashMode == null) splashMode = 'Kathy';

		// 首次设置必须早于任何 logo / splash；内置 FlxSplash 由 FlxGame 在 resetGame 时创建，
		// 无法中途插入，所以首次启动时一律先跳掉，设置完成后再手动补上。
		var firstLaunchPending:Bool = (FlxG.save.data.flashing == null && !FirstLaunchState.leftState);

		var skipSplash:Bool = true;
		var initialGameState:Class<flixel.FlxState> = LogoState;
		switch (splashMode)
		{
			case 'Flixel':
				skipSplash = !firstLaunchPending; // 首次设置完成后再手动显示 FlxSplash
				initialGameState = TitleState;
			case 'None':
				skipSplash = true; // 不显示任何开屏，直接进入游戏
				initialGameState = TitleState;
			case 'Flixel+':
				skipSplash = true; // 不显示官方 splash，使用增强版风车开屏
				initialGameState = EnhancedFlixelState;
			default: // 'Kathy'
				skipSplash = true;
				initialGameState = LogoState; // 自定义 Logo 开屏，结束后进入 TitleState
		}

		// 命令行直启：开屏画面仍由上面的 splashMode 决定，这里只预填参数。
		// 开屏结束后的跳转目标由各个「开屏结束态」(LogoState / TitleState / EnhancedFlixelState) 按 commandLineLaunch 决定。
		#if MODS_ALLOWED
		if (commandLineLaunch != null)
		{
			CommandLineLaunchState.launchData = commandLineLaunch;
		}
		#end

		// addChild(new FlxGame(game.width, game.height, #if COPYSTATE_ALLOWED !CopyState.checkExistingFiles() ? CopyState : #end initialGameState, game.framerate, game.framerate, skipSplash, game.startFullscreen));

		var bootState:Class<flixel.FlxState> = initialGameState;
		#if COPYSTATE_ALLOWED
		// 资源复制必须最先做，否则 FirstLaunchState 读不到语言包
		if (!CopyState.checkExistingFiles())
			bootState = CopyState;
		#end
		if (firstLaunchPending)
		{
			var isCopyState:Bool = false;
			#if COPYSTATE_ALLOWED
			isCopyState = (bootState == CopyState);
			#end
			if (!isCopyState)
				bootState = FirstLaunchState;
		}

		#if android
		// 玩家可在设置里关闭完整性提示；此时连检测都不做，避免无谓 JNI 调用。
		// 此处尚未 loadPrefs，直接读已 bind 的 FlxG.save.data；老存档没有该键时默认开启。
		var showIntegrityWarningRaw:Dynamic = Reflect.field(FlxG.save.data, 'showIntegrityWarning');
		var showIntegrityWarning:Bool = (showIntegrityWarningRaw == null) ? true : (showIntegrityWarningRaw:Bool);

		if (showIntegrityWarning)
		{
			// 包名 / 签名证书 /（可选）APK 哈希与发布版不一致时记录待显示的提示。
			// 首次设置尚未完成时不在此时弹出：等 FirstLaunchState 保存语言后再显示；
			// 其它情况在 postGameStart（设置与语言已加载）后再切入。
			var integrity = AppIntegrity.check();
			trace('[AppIntegrity] ' + AppIntegrity.summary(integrity));
			if (!integrity.ok)
			{
				if (firstLaunchPending)
					IntegrityWarningState.showAfterFirstLaunch = true;
				else
					IntegrityWarningState.pendingState = Type.createInstance(bootState, []);
			}
		}
		#end

		var game:FlxGame = new FlxGame(game.width, game.height, bootState,
			#if (flixel < "5.0.0") game.zoom, #end game.framerate, game.framerate, skipSplash, game.startFullscreen);
		if (ClientPrefs.data.soundTrayStyle == 'Funkin') {
			@:privateAccess
			game._customSoundTray = backend.FunkinSoundTray;
		}
		else if (ClientPrefs.data.soundTrayStyle == 'Kathy') {
			@:privateAccess
			game._customSoundTray = backend.KathySoundTray;
		}
		else if (ClientPrefs.data.soundTrayStyle == 'Dave') {
			@:privateAccess
			game._customSoundTray = backend.DaveEngineSoundTray;
		}
		addChild(game);

		#if android
		// 外部 Activity（文件选择器、授权页等）返回后重钉帧率，见 applyFramerateOnResume
		if (Lib.current.stage.window != null)
			Lib.current.stage.window.onActivate.add(applyFramerateOnResume);
		#end

		// HaxeUI 焦点清理钩子：必须在 HaxeUI Toolkit 首次初始化之前注册，
		// 保证切换 state 时我们的清理先于 HaxeUI ScreenImpl 的组件移除执行（见 FreeplayState.initHaxeUIFocusCleanup）。
		FreeplayState.initHaxeUIFocusCleanup();

		// 创建 fpsLayer 作为 FPS 计数器的统一容器
		fpsLayer = new Sprite();
		fpsLayer.x = 0;
		fpsLayer.y = 0;
		Lib.current.stage.addChild(fpsLayer);

		// fpsVar 现在内部支持 Psych 和 Simple 两种渲染模式
		fpsVar = new FPSCounter(10, 3, 0xFFFFFF);
		fpsLayer.addChild(fpsVar);
		
		// 根据设置更新 fpsLayer 的位置和缩放
		updateFPSLayer();
		Lib.current.stage.align = "tl";
		Lib.current.stage.scaleMode = StageScaleMode.SHOW_ALL;
		Lib.current.stage.quality = ClientPrefs.getStageQuality();

		#if desktop
		// 无边框模式下替代系统标题栏的游戏内伪标题栏
		titleBar = new PseudoTitleBar();
		titleBar.onExit = function() {
			requestExit();
		};
		titleBar.onFrameChanged = function() {
			updateFPSLayer();
		};
		Lib.current.stage.addChild(titleBar);
		// postGameStart may already have fired before this overlay existed.
		// Mirror the saved flag so the immediate apply below does not undo the
		// startup borderless state when ClientPrefs has not finished loading.
		if (FlxG.save.data != null)
		{
			var savedBorderless:Dynamic = Reflect.field(FlxG.save.data, 'borderless');
			if (savedBorderless != null) ClientPrefs.data.borderless = (savedBorderless == true);
		}
		PseudoTitleBar.applySettings();
		#end

		// 创建游戏日志显示（放在伪标题栏之后，使其层级更高、始终可见）
		gameLogVar = new GameLogDisplay();
		gameLogVar.setEnabled(ClientPrefs.data.enableGameLog);
		Lib.current.stage.addChild(gameLogVar);

		// 崩溃弹层「返回主菜单 / 重启应用」时终止所有在播放的音频。
		// 光靠 FlxG.switchState() 是不够的：
		//   1) FlxG.sound.playMusic() 会把 music 设为 persist=true，而 FlxGame.switchState()
		//      里的 FlxG.sound.destroy() 会跳过 persist 声音 -> 伴奏继续播；
		//   2) FlxSound.destroy() 内部会 group.remove(this) 改动 FlxG.sound.list.members，
		//      destroy() 的 for-in 遍历因此会漏掉一部分（vocals / opponentVocals / inst / 打击音池）-> 人声继续播；
		//   3) FlxG.vcr.paused 只停 Haxe 层 update，底层音频线程照常播放。
		// 所以这里主动逐层停，并且遍历 list 的副本（stop()/destroy() 会改动原数组）。
		backend.CrashHandler.stopAllAudioImpl = function()
		{
			// ① 主音乐（伴奏）：persist=true，flixel 的 state 切换不会动它
			try
			{
				var music = FlxG.sound.music;
				if (music != null)
				{
					music.onComplete = null; // 断开 PlayState 绑定的 finishSong，避免 stop 触发后续逻辑
					music.stop();
				}
			}
			catch (e:Dynamic) { trace('[CrashHandler] stop music failed: ' + Std.string(e)); }

			// ② 所有 FlxSound：人声 / opponentVocals / inst / SFX / 打击音对象池
			try
			{
				var sounds = FlxG.sound.list.members.copy();
				for (snd in sounds)
				{
					if (snd == null) continue;
					try
					{
						snd.onComplete = null;
						snd.stop();
					}
					catch (e:Dynamic) {}
				}
			}
			catch (e:Dynamic) { trace('[CrashHandler] stop sounds failed: ' + Std.string(e)); }

			// ③ 底层兜底：停掉所有 OpenFL SoundChannel（含不归 flixel 管理的音源）。
			//    SoundMixer.stopAll() 内部从后往前遍历，不会因注销 channel 而漏项。
			try { openfl.media.SoundMixer.stopAll(); }
			catch (e:Dynamic) { trace('[CrashHandler] SoundMixer.stopAll failed: ' + Std.string(e)); }
		};

		// 报错弹层期间让鼠标可见：游戏平时隐藏系统光标、用 flixel 自绘的 cursor.png，
		// 而弹层是置顶的 OpenFL 覆盖层，会把自绘光标整个盖住 -> 屏幕上完全看不到鼠标。
		// 系统光标由 OS 绘制、永远在最上层；关闭弹层后恢复游戏原本的光标设置。
		var savedUseSystemCursor:Bool = false;
		var savedMouseVisible:Bool = false;
		var cursorStateSaved:Bool = false;
		backend.CrashHandler.showCursorImpl = function()
		{
			if (!cursorStateSaved)
			{
				savedUseSystemCursor = FlxG.mouse.useSystemCursor;
				savedMouseVisible = FlxG.mouse.visible;
				cursorStateSaved = true;
			}
			try { FlxG.mouse.useSystemCursor = true; } catch (e:Dynamic) {} // -> Mouse.show() + 隐藏自绘光标
			try { openfl.ui.Mouse.show(); } catch (e:Dynamic) {}            // 双保险
		};
		backend.CrashHandler.restoreCursorImpl = function()
		{
			if (!cursorStateSaved) return;
			cursorStateSaved = false;
			try
			{
				FlxG.mouse.useSystemCursor = savedUseSystemCursor;
				FlxG.mouse.visible = savedMouseVisible;
			}
			catch (e:Dynamic) { trace('[CrashHandler] restore cursor failed: ' + Std.string(e)); }
		};

		// 注入崩溃弹层「回主菜单」的实现（CrashHandler 不直接依赖 flixel / states）
		backend.CrashHandler.gotoTitleImpl = function()
		{
			try
			{
				FlxG.switchState(new TitleState());
			}
			catch (e:Dynamic)
			{
				trace('[CrashHandler] gotoTitleImpl failed: ' + Std.string(e));
			}
			// TitleState 的 initialized 此时已为 true，不会再自己播菜单音乐；
			// 上面刚把音频全停了，这里主动把主菜单 BGM 接回来（persist=true，
			// switchState() 的 FlxG.sound.destroy() 不会销毁它）。
			// 直接给目标音量而非 fadeIn，避免与 TitleState 的淡入 tween 打架。
			try { FlxG.sound.playMusic(Paths.menuMusicAudio(), 0.7); }
			catch (e:Dynamic) { trace('[CrashHandler] restore menu music failed: ' + Std.string(e)); }
		};

		// 崩溃弹层显示期间暂停游戏更新：用 flixel 官方的 VCR 暂停。
		// 注意：不能用 FlxG.state.active=false —— FlxGame.update() 首行会直接 return，
		// 连带把其后的 switchState() 永久挂起（切状态请求排不上队）。
		// FlxG.vcr.paused 在 onEnterFrame 里提前跳过整个 step()/update()，同样能停掉
		// state/tween/输入/插件/相机/声音更新，但 _nextState != null 时仍允许执行切换。
		backend.CrashHandler.pauseGameImpl = function()
		{
			try { FlxG.vcr.paused = true; } catch (e:Dynamic) {}
		};
		backend.CrashHandler.resumeGameImpl = function()
		{
			try { FlxG.vcr.paused = false; } catch (e:Dynamic) {}
		};

		Language.load();

	#if (linux || mac) // fix the app icon not showing up on the Linux Panel / Mac Dock
	var icon = Image.fromFile("icon.png");
	Lib.current.stage.window.setIcon(icon);
	#end

	#if (cpp && windows && !mobile)
	// 检测管理员权限并更新窗口标题
	checkAndUpdateAdminTitle();
	#end

		#if html5
		FlxG.autoPause = false;
		FlxG.mouse.visible = false;
		#end

		FlxG.fixedTimestep = ClientPrefs.data.fixedTimestep;
		FlxG.game.focusLostFramerate = #if mobile 30 #else 60 #end;
		#if web
		FlxG.keys.preventDefaultKeys.push(TAB);
		#else
		FlxG.keys.preventDefaultKeys = [TAB];
		#end

		#if DISCORD_ALLOWED
		DiscordClient.prepare();
		#end

		#if desktop
		FlxG.stage.addEventListener(KeyboardEvent.KEY_UP, onKeyPress);
		// F5 / Shift+F5 长按 2 秒确认的清理热键
		FlxG.stage.addEventListener(KeyboardEvent.KEY_DOWN, onKeyDown);
		#end

		#if mobile
		#if android FlxG.android.preventDefaultKeys = [BACK]; #end
		// 保持屏幕常亮（全局，默认开）；同时同步 Lime 超时与 Android 窗口 flag
		MobileUtil.setKeepScreenOn(ClientPrefs.data.keepScreenOn);
		#end

		// Application.current.window.vsync = ClientPrefs.data.vsync;

		// shader coords fix：窗口缩放期间可能一帧内收到多次 resize，统一标脏，
		// 由每帧的 flushResizeRefresh() 合并执行一次（全平台通用）。
		FlxG.signals.gameResized.add(function(w, h)
		{
			requestResizeRefresh();
		});

		// 监听 stage 窗口大小变化，更新 FPS 计数器位置
		Lib.current.stage.addEventListener(Event.RESIZE, function(e:Event):Void
		{
			requestResizeRefresh();
		});

		#if (desktop && !mobile)
		setCustomCursor();
		#end

		// 添加应用激活/停用事件监听
		Lib.current.stage.addEventListener(Event.DEACTIVATE, onAppDeactivate);
		Lib.current.stage.addEventListener(Event.ACTIVATE, onAppActivate);

		// 动态窗口标题：每帧检测当前状态是否切换，切换时刷新标题
		Lib.current.stage.addEventListener(Event.ENTER_FRAME, onWindowTitleFrame);

		#if (cpp && windows && !mobile)
		// 延迟初始化窗口关闭回调，确保窗口完全创建后再设置
		haxe.Timer.delay(function()
		{
			backend.Native.setCloseCallback();
			// 注册 Windows 模态拖动/缩放的定时器重绘钩子
			backend.Native.setSizeMoveHandlers(onSizeMoveTick, onSizeMoveExit);
			// 窗口可能晚于 Main 构造才真正可见，这里再确认一次深色标题栏
			applyDarkTitleBar();
			// 启动关闭检查定时器
			startCloseCheckTimer();
		}, 100); // 延迟 100ms，更快启用关闭拦截
		#end
	}

	/**
	 * 渐隐关闭应用（仅Windows桌面端）
	 */
	#if (cpp && windows && !mobile)
	private static var isExiting:Bool = false;
	private static var closeCheckTimer:haxe.Timer = null;

	private static function checkCloseRequest():Void
	{
		if (backend.Native.isClosingRequested())
		{
			// 重置标志
			backend.Native.resetClosingRequested();

			// 停止定时器
			if (closeCheckTimer != null)
			{
				closeCheckTimer.stop();
				closeCheckTimer = null;
			}

			// 执行关闭流程
			startFadeOutAndExit();

			return; // 停止检查
		}
	}

	// 启动关闭请求检查（使用较慢的定时器减少性能影响）
	private static function startCloseCheckTimer():Void
	{
		if (closeCheckTimer != null)
			return; // 已经在运行

		closeCheckTimer = new haxe.Timer(100); // 每 100ms 检查一次（每秒 10 次）
		closeCheckTimer.run = checkCloseRequest;
	}

	// 停止关闭请求检查
	private static function stopCloseCheckTimer():Void
	{
		if (closeCheckTimer != null)
		{
			closeCheckTimer.stop();
			closeCheckTimer = null;
		}
	}

	// ---------------------------------------------------------------------
	// Windows 模态拖动/缩放：定时器重绘（B，仅系统菜单等兜底场景）
	// 标题栏拖动与边框缩放已改为非模态；若仍进入 DefWindowProc 模态循环，
	// WM_TIMER 只负责把当前已渲染的帧重新画出来并 flip，绝不推进 FlxGame 逻辑。
	// ---------------------------------------------------------------------
	private static function onSizeMoveTick():Void
	{
		if (Lib.current == null || Lib.current.stage == null) return;

		@:privateAccess
		{
			var stage = Lib.current.stage;
			var win = stage.window;
			if (win != null)
			{
				var w = Std.int(win.width * win.scale);
				var h = Std.int(win.height * win.scale);
				// 缩放窗口时同步 Stage 尺寸与 viewport；Event.RESIZE 的重活已被
				// Native.isInSizeMove 短路，此处只做轻量更新。
				if (w != stage.stageWidth || h != stage.stageHeight)
					stage.__resize();
			}
			var prevForce = stage.__forceRender;
			stage.__forceRender = true;
			stage.__renderAfterEvent();
			stage.__forceRender = prevForce;
		}
	}

	private static function onSizeMoveExit():Void
	{
		// 松手后统一做一次完整刷新，补齐拖动期间跳过的 resetSpriteCache /
		// PseudoTitleBar.layout / FPS 浮层定位等重活。
		if (FlxG.stage != null)
		{
			@:privateAccess FlxG.stage.__resize();
		}
		flushResizeRefresh();
	}

	private static function startFadeOutAndExit():Void
	{
		// 防止重复执行
		if (isExiting)
			return;
		isExiting = true;

		// 直接点窗口关闭按钮时不经过 requestExit，这里也要收尾渲染
		if (backend.RenderClock.active) backend.RenderClock.abort('app exit (close button)', true);

		// 停止关闭检查定时器（性能优化）
		stopCloseCheckTimer();

		// 立即静音音乐（无延迟）
		if (FlxG.sound.music != null)
		{
			FlxG.sound.music.volume = 0;
		}

		// 立即播放关闭音效（无延迟）
		FlxG.sound.play(Paths.sound('BA/UI_BattleComplete'), 0.75, false);

		// 短暂延迟后开始渐隐（让音效开始播放）
		haxe.Timer.delay(function()
		{
			// 执行渐隐动画，持续500ms
			backend.Native.fadeOutWindow(500);

			// 延迟退出
			haxe.Timer.delay(function()
			{
				// 关闭 Discord（如果已初始化）
				#if DISCORD_ALLOWED
				if (DiscordClient.isInitialized)
					DiscordClient.shutdown();
				#end

				// 退出应用
				LimeSystem.exit(0);
			}, 550); // 550ms = 500ms 渐隐 + 50ms 缓冲
		}, 20); // 20ms 延迟，极快响应
	}
	#end

	/** Shared quit path for the in-game title bar and other UI entry points. */
	public static var isExitRequested:Bool = false;

	public static function requestExit():Void
	{
		if (isExitRequested) return;
		isExitRequested = true;

		// 先收尾渲染再保存设置：abort 会恢复被渲染临时改掉的 framerate，
		// 否则会把 60 之类的临时值写进玩家存档，并留下未 finalize 的 MP4。
		if (backend.RenderClock.active) backend.RenderClock.abort('app exit', true);

		try
		{
			ClientPrefs.saveSettings();
		}
		catch (e:Dynamic)
		{
			trace('Failed to save settings before exit: $e');
		}

		#if (cpp && windows && !mobile)
		startFadeOutAndExit();
		#else
		#if DISCORD_ALLOWED
		try
		{
			if (DiscordClient.isInitialized) DiscordClient.shutdown();
		}
		catch (e:Dynamic) {}
		#end
		LimeSystem.exit(0);
		#end
	}

	// 应用进入后台时调用
	private function onAppDeactivate(e:Event):Void
	{
		if (isInBackground || !ClientPrefs.data.backgroundVolume || FreeplayState.isFreeplayPlayingMusic)
			return;
		isInBackground = true;

		// 取消正在进行的恢复动画（如果存在）
		if (backgroundVolumeTween != null)
		{
			backgroundVolumeTween.cancel();
			backgroundVolumeTween = null;
		}

		// 保存当前音量
		originalVolume = FlxG.sound.volume;

		// 创建降低音量的动画
		backgroundVolumeTween = FlxTween.tween(FlxG.sound, {volume: ClientPrefs.data.backgroundVolumeLevel}, 1, {
			ease: FlxEase.quadOut,
			onComplete: function(twn:FlxTween)
			{
				backgroundVolumeTween = null;
			}
		});
	}

	// 应用回到前台时调用
	private function onAppActivate(e:Event):Void
	{
		#if (cpp && windows && !mobile)
		// 部分系统上 DWM 要等一次激活状态变化才真正重绘标题栏，回前台时再确认一次
		applyDarkTitleBar();
		#end

		if (!isInBackground)
			return;
		isInBackground = false;

		// 切回前台后窗口尺寸/缩放可能变化（状态栏、导航栏、DPI 等），重新同步 FPS 计数器布局。
		// 延迟一帧，等待 stage 尺寸稳定后再计算，避免用旧尺寸得到错误缩放。
		haxe.Timer.delay(function()
		{
			updateFPSLayer();
		}, 30);

		// 未开启后台音量功能时，仅重同步 FPS 布局即可，不恢复音量
		if (!ClientPrefs.data.backgroundVolume)
			return;

		// 取消正在进行的降低动画（如果存在）
		if (backgroundVolumeTween != null)
		{
			backgroundVolumeTween.cancel();
			backgroundVolumeTween = null;
		}

		// 创建恢复音量的动画
		backgroundVolumeTween = FlxTween.tween(FlxG.sound, {volume: originalVolume}, 0.5, {
			ease: FlxEase.quadOut,
			onComplete: function(twn:FlxTween)
			{
				backgroundVolumeTween = null;
			}
		});
	}

	#if (cpp && windows && !mobile)
	/**
	 * 把 Windows 原生标题栏切换为深色：
	 * Win10 1809+ 使用 DWM 深色模式；Win11 额外套用引擎界面的配色。
	 */
	private static function applyDarkTitleBar():Void
	{
		backend.Native.setDarkTitleBar(true, 0x202028, 0xF1F1F5, 0x30303A);
	}

	/**
	 * 检测管理员权限并更新窗口标题
	 */
	private static function checkAndUpdateAdminTitle():Void
	{
		// 检测是否具有管理员权限
		isAdminCached = backend.Native.isAdmin();

		// 更新窗口标题
		updateWindowTitle();
	}
	#end

	/**
	 * 更新窗口标题。
	 *
	 * useCustomWindowTitle=true  ：使用“伪窗口标题”设置，并接管动态标题。
	 * useCustomWindowTitle=false ：完全不修改窗口标题，保留游戏/模组原始标题。
	 */
	public static function updateWindowTitle(force:Bool = true):Void
	{
		if (Lib.current.stage != null && Lib.current.stage.window != null)
		{
			var window = Lib.current.stage.window;

			if (!ClientPrefs.data.useCustomWindowTitle)
			{
				// 关闭自定义标题时，如果当前标题仍是引擎上一次写入的伪标题，
				// 恢复成应用原始标题；如果已被模组改成别的值，则不要覆盖它。
				if (force && _lastAppliedWindowTitle != null && window.title == _lastAppliedWindowTitle)
				{
					var originalTitle:String = Application.current.meta.get('title');
					if (originalTitle == null) originalTitle = "Kathy Engine";
					window.title = originalTitle;
				}

				_lastAppliedWindowTitle = null;
				return;
			}

			var baseTitle:String = ClientPrefs.data.windowTitle != null ? ClientPrefs.data.windowTitle : Application.current.meta.get('title');
			if (baseTitle == null) baseTitle = "Kathy Engine";

			var adminSuffix:String = "";
			#if (cpp && windows && !mobile)
			if (isAdminCached) adminSuffix = " (Administrator)";
			#end

			// 未启用动态窗口标题时，仅显示基础标题
			if (!ClientPrefs.data.dynamicWindowTitle)
			{
				var title:String = baseTitle + adminSuffix;
				window.title = title;
				_lastAppliedWindowTitle = title;
				return;
			}

			var parts:Array<String> = [baseTitle + adminSuffix];

			// 当前模组名称
			if (ClientPrefs.data.windowTitleShowMod)
			{
				var modName:String = Mods.currentModDirectory;
				if (modName != null && modName.length > 0)
					parts.push("Mod: " + modName);
			}

			// 游玩中：显示当前曲目（实时信息）
			if (Std.isOfType(FlxG.state, PlayState) && PlayState.SONG != null)
			{
				if (ClientPrefs.data.windowTitleShowSong)
				{
					var songStr:String = PlayState.SONG.song;
					if (ClientPrefs.data.windowTitleShowDifficulty)
						songStr += " (" + Difficulty.getString() + ")";
					parts.push("Playing: " + songStr);
				}
			}
			else if (ClientPrefs.data.windowTitleShowState)
			{
				// 非游玩状态：显示当前界面/状态名称
				var stateName:String = (FlxG.state == null) ? "Unknown" : Type.getClassName(Type.getClass(FlxG.state)).split('.').pop();
				parts.push("Screen: " + stateName);
			}

			var title:String = parts.join(" | ");
			window.title = title;
			_lastAppliedWindowTitle = title;
		}
	}


	// 每帧检测状态切换（仅在状态实例变化时刷新窗口标题，避免重复设置）
	private static var _lastWindowTitleState:Dynamic = null;
	private static var _lastAppliedWindowTitle:String = null;
	// ---------------------------------------------------------------------
	// resize 重活每帧合并（全平台）
	// 缩放窗口时 WM_SIZE / Event.RESIZE / gameResized 可能一帧内触发多次，
	// 这里只置脏标记，由 ENTER_FRAME 统一执行一次，避免重复 resetSpriteCache。
	// ---------------------------------------------------------------------
	private static var resizeRefreshPending:Bool = false;

	private static function requestResizeRefresh():Void
	{
		resizeRefreshPending = true;
	}

	private static function flushResizeRefresh():Void
	{
		if (!resizeRefreshPending) return;
		resizeRefreshPending = false;

		// 统一交给 updateFPSLayer() 管理 fpsLayer / fpsVar，不要再单独给 fpsVar 传 ratio 缩放，
		// 否则 Game 模式下 fpsLayer 已缩放，再加 fpsVar 自身缩放会叠加放大。
		updateFPSLayer();

		if (fpsVar != null) fpsVar.positionFPS(10, 3, 1);
		if (gameLogVar != null) gameLogVar.updatePositionOnResize();

		if (FlxG.cameras != null)
		{
			for (cam in FlxG.cameras.list)
			{
				if (cam != null && cam.filters != null)
					resetSpriteCache(cam.flashSprite);
			}
		}

		if (FlxG.game != null)
			resetSpriteCache(FlxG.game);
	}

	private static function onWindowTitleFrame(_):Void
	{
		#if (debug && cpp && desktop && !mobile)
		checkGcMemorySoftLimit();
		probeStutter();
		#end
		#if desktop
		onF5HoldFrame(); // F5 长按 1.5 秒确认进度
		#end
		var cur = FlxG.state;
		if (cur != _lastWindowTitleState)
		{
			_lastWindowTitleState = cur;
			updateWindowTitle(false);
		}

		flushResizeRefresh();
	}

	/**
	 * 根据 fpsLayer 设置调整 FPS 计数器图层的缩放和位置
	 * "Stage" - 屏幕像素坐标系，不受游戏缩放影响
	 * "Game"  - 1280x720 游戏坐标系，随游戏一起缩放并居中
	 * 
	 * 注意：此函数统一管理 fpsLayer 的缩放/偏移和计数器在 fpsLayer 内的位置，
	 *       避免 positionFPS/positionSimpleInfo 的双重缩放问题
	 */
	public static function updateFPSLayer():Void
	{
		if(fpsLayer == null) return;

		// 始终保持在 Lib.current.stage 上，避免渲染兼容性问题
		if(fpsLayer.parent != Lib.current.stage) {
			if(fpsLayer.parent != null) {
				fpsLayer.parent.removeChild(fpsLayer);
			}
			Lib.current.stage.addChild(fpsLayer);
			#if desktop
			if (titleBar != null) titleBar.bringFrameAbove(fpsLayer);
			#end
		}

		var screenWidth:Float = Lib.current.stage.stageWidth;
		var screenHeight:Float = Lib.current.stage.stageHeight;

		#if desktop
		var frameBorder = PseudoTitleBar.getFrameBorder();
		var content = PseudoTitleBar.getGameContentRect();
		#else
		var frameBorder = 0.0;
		var content = {x: 0.0, y: 0.0, width: screenWidth, height: screenHeight};
		#end

		if (content.width <= 0 || content.height <= 0)
			content = {x: 0.0, y: 0.0, width: screenWidth, height: screenHeight};

		// 先更新可见性（applySettings 会被调用，可能覆盖位置）
		updateFPSCounterVisibility();

		if(ClientPrefs.data.fpsLayer == "Game") {
			// Game 模式：与游戏画面对齐 —— 等比缩放 + 居中偏移
			var gameWidth:Float = 1280;
			var gameHeight:Float = 720;
			var scale:Float = Math.min(content.width / gameWidth, content.height / gameHeight);

			fpsLayer.scaleX = scale;
			fpsLayer.scaleY = scale;
			fpsLayer.x = content.x + (content.width - gameWidth * scale) / 2;
			fpsLayer.y = content.y + (content.height - gameHeight * scale) / 2;

			// fpsVar 在 fpsLayer 内部，使用 1280x720 坐标（无额外缩放）
			if(fpsVar != null) {
				fpsVar.scaleX = 1;
				fpsVar.scaleY = 1;

				var spacing:Float = ClientPrefs.data.fpsSpacing;
				var isRight:Bool = ClientPrefs.data.fpsPosition.indexOf("RIGHT") != -1;
				var isBottom:Bool = ClientPrefs.data.fpsPosition.indexOf("BOTTOM") != -1;
				fpsVar.x = isRight ? (gameWidth - 220 - spacing) : spacing;
				fpsVar.y = isBottom ? (gameHeight - 40 - spacing) : spacing;
			}
		} else {
			// Stage 模式：不缩放 fpsLayer，使用屏幕像素坐标。
			// 伪边框开启时，把整个 stage 坐标空间等比缩进到游戏区域内部，
			// 这样所有 FPS 样式都会自动避开边框。
			if (frameBorder > 0) {
				var scale:Float = Math.min(content.width / screenWidth, content.height / screenHeight);
				fpsLayer.scaleX = scale;
				fpsLayer.scaleY = scale;
				fpsLayer.x = content.x + (content.width - screenWidth * scale) / 2;
				fpsLayer.y = content.y + (content.height - screenHeight * scale) / 2;
			} else {
				fpsLayer.scaleX = 1;
				fpsLayer.scaleY = 1;
				fpsLayer.x = 0;
				fpsLayer.y = 0;
			}

			// Stage 模式下，positionFPS 使用 stage 坐标逻辑
			if(fpsVar != null) {
				fpsVar.positionFPS(10, 3, 1);
			}
		}
	}

	/**
	 * 根据 fpsStyle 和 showFPS 设置更新 FPS 计数器的可见性
	 * fpsVar 内部已支持 Psych 和 Simple 两种渲染模式
	 */
	public static function updateFPSCounterVisibility():Void
	{
		if(fpsVar != null) {
			fpsVar.visible = ClientPrefs.data.showFPS && !forceHideFPS;
			fpsVar.applySettings();
		}
	}

	static function resetSpriteCache(sprite:Sprite):Void
	{
		@:privateAccess {
			sprite.__cacheBitmap = null;
			sprite.__cacheBitmapData = null;
		}
	}

	#if desktop
	// F5 / Shift+F5 长按确认清理：按住 2 秒后触发（含 0.5 秒飞入），右上角显示进度。
	private static inline var F5_HOLD_SECONDS:Float = 2.0;
	private static var f5HoldStart:Float = -1;   // <0 表示当前未在按住
	private static var f5HoldAll:Bool = false;    // 按下瞬间锁定的 Shift 状态
	private static var f5ConfirmHud:debug.HoldConfirmHud = null;

	/** 每帧推进确认进度；满 2 秒时执行一次清理 + 刷新。 */
	private static function onF5HoldFrame():Void
	{
		if (f5HoldStart < 0) return;
		var elapsed = haxe.Timer.stamp() - f5HoldStart;
		var progress = elapsed / F5_HOLD_SECONDS;
		if (f5ConfirmHud != null) f5ConfirmHud.update(progress);
		if (progress < 1) return;

		// 触发前先复位，避免清理/GC 期间 KEY_UP 丢失导致重复触发
		var all = f5HoldAll;
		f5HoldStart = -1;
		if (f5ConfirmHud != null) f5ConfirmHud.hide();
		executeF5Cleanup(all);
	}

	/** 真正执行：清资源 + GC + 重载 state。 */
	private static function executeF5Cleanup(all:Bool):Void
	{
		trace(all
			? backend.Language.getWithFallback('f5_trace_clean_all', '[F5] BA transition + clear all assets + GC + reload state...')
			: backend.Language.getWithFallback('f5_trace_clean', '[F5] Clear unused assets + GC + reload state with transition...'));

		var current = FlxG.state;
		if (current == null) return;
		var stateType:Class<flixel.FlxState> = Type.getClass(current);
		if (stateType == null) return;
		var newState:flixel.FlxState = null;
		try { newState = Type.createInstance(stateType, []); }
		catch (e:Dynamic) { trace(backend.Language.getWithFallback('f5_trace_fail', '[F5] Failed to rebuild state: {0}', [Std.string(e)])); return; }

		if (all)
		{
			// Shift+F5：强制 BA 转场显示 37 号贴图，图片飞入完成后再执行全清 + GC + 重载。
			// 同步的全清/GC 会阻塞主线程，画面就定格在转场图片上，之后立刻重载（无额外转场）。
			backend.CustomFadeTransition.forceStyle = 'Blue Archive';
			// 跟随玩家的 Blue Archive 语言设置（含 CN 目录的 _kr 命名差异），不再写死 CN
			backend.CustomFadeTransition.forceBAImage = backend.CustomFadeTransition.baImageKey(37);
			backend.CustomFadeTransition.forceReloadText = 'Cleaning up...'; // 短文案，避免换行
			backend.CustomFadeTransition.forceReloadColor = 0xFF6B6B; // 偏红色

			backend.CustomFadeTransition.isReloading = true;
			backend.CustomFadeTransition.reloadingStateType = stateType;
			backend.CustomFadeTransition.finishCallback = function()
			{
				backend.CustomFadeTransition.finishCallback = null; // 只执行一次
				// 保护正在显示的转场图 + 黑色遮罩：否则全清会销毁它们，GC 定格时露出绿屏（丢失贴图占位色）
				Paths.clearAllMemory(backend.CustomFadeTransition.protectedGraphics);
				System.gc();
				#if cpp
				cpp.NativeGc.run(true);
				#end
				Paths.clearAtlasCache();
				backend.CustomFadeTransition.protectedGraphics = []; // 转场即将关闭，解除记录
				FlxG.switchState(newState); // 无转场：立刻重载，画面在 GC 期间定格于转场图
			};

			// 直接 openSubState：不能用 MusicBeatState.startTransition，它会覆盖 finishCallback。
			current.openSubState(new backend.CustomFadeTransition(0.6, false));
			return;
		}

		// 普通 F5：清未保护资源 + GC + 带转场刷新
		Paths.clearUnusedMemory(); // 内部已含 System.gc()/NativeGc.run(true)
		Paths.clearAtlasCache();

		// 带转场：保留 isReloading 标记，让转场页显示 "Reloading..."
		backend.CustomFadeTransition.isReloading = true;
		backend.CustomFadeTransition.reloadingStateType = stateType;
		if (Std.isOfType(current, backend.MusicBeatState))
			backend.MusicBeatState.startTransition(newState);
		else
			FlxG.switchState(newState);
	}

	/** KEY_DOWN：开始按住计时（keydown 连发时忽略）。 */
	private function onKeyDown(event:KeyboardEvent):Void
	{
		if (event.keyCode != Keyboard.F5) return;
		if (f5HoldStart >= 0) return;
		event.preventDefault();
		f5HoldStart = haxe.Timer.stamp();
		f5HoldAll = event.shiftKey; // 锁定按下瞬间的状态，中途松开 Shift 不切换模式
		if (f5ConfirmHud == null)
		{
			f5ConfirmHud = new debug.HoldConfirmHud();
			Lib.current.stage.addChild(f5ConfirmHud);
		}
		f5ConfirmHud.show(f5HoldAll);
	}
	#end

	function onKeyPress(event:KeyboardEvent)
	{
		if (Controls.instance.justReleased('fullscreen'))
		{
			// 交给 Lime/OpenFL 处理全屏切换：手动改窗口尺寸在高 DPI / 多显示器下
			// 会把全屏窗口缩成半屏，或打断全屏过渡。
			FlxG.fullscreen = !FlxG.fullscreen;
		}

		// F3键切换日志显示
		if (event.keyCode == Keyboard.F3 && gameLogVar != null)
		{
			gameLogVar.toggleVisibility();
		}

		// F5 松开：取消长按确认（未达 1.5 秒则不执行任何操作）
		#if desktop
		if (event.keyCode == Keyboard.F5)
		{
			f5HoldStart = -1;
			if (f5ConfirmHud != null) f5ConfirmHud.hide();
			return;
		}
		#end

		// 原版 Debug 显示面板的独立开关+模式循环热键（Off/Simple/Advanced）
		if (event.keyCode == ClientPrefs.data.fpsDebugHotkey && fpsVar != null)
		{
			fpsVar.cycleDebugMode();
		}

		/*#if (cpp && windows && !mobile)
			// 拦截 ESC 键，执行渐隐关闭
			if (event.keyCode == Keyboard.ESCAPE)
			{
				// 阻止默认的 ESC 行为
				event.preventDefault();
				event.stopPropagation();
				event.stopImmediatePropagation();

				// 执行渐隐关闭
				startFadeOutAndExit();
			}
			#end */

	}

	function setCustomCursor():Void
	{
		FlxG.mouse.load('assets/shared/images/cursor.png');
	}

	/**
	 * 解析命令行参数，填充 commandLineLaunch。
	 * 支持的参数：
	 *   --mod <模组名>   --week <周名>   --song <曲目名>   --diff <难度>
	 *   --play "模组|周|曲目|难度"   或位置参数：模组 周 曲目 [难度]
	 *   --help / -h   打印帮助
	 */
	function parseCommandLineArgs():Void
	{
		var args:Array<String> = Sys.args();
		if (args == null || args.length == 0)
			return;

		var mod:String = null;
		var week:String = null;
		var song:String = null;
		var diff:String = null;

		var i:Int = 0;
		while (i < args.length)
		{
			var a:String = args[i];
			function nextArg():String
			{
				if (i + 1 < args.length)
					return args[++i];
				return null;
			}
			switch (a.toLowerCase())
			{
				case '-mod', '--mod', '/mod':
					mod = nextArg();
				case '-week', '--week', '/week':
					week = nextArg();
				case '-song', '--song', '/song':
					song = nextArg();
				case '-diff', '--diff', '-difficulty', '--difficulty', '/diff':
					diff = nextArg();
				case '-play', '--play', '-launch', '--launch':
					var parts:Array<String> = nextArg().split('|');
					if (mod == null && parts.length > 0) mod = parts[0];
					if (week == null && parts.length > 1) week = parts[1];
					if (song == null && parts.length > 2) song = parts[2];
					if (diff == null && parts.length > 3) diff = parts[3];
				case '-h', '--help', '/help', '-?', '/?':
					printLaunchHelp();
					return;
				default:
					// 位置参数：mod week song [diff]
					if (mod == null) mod = a;
					else if (week == null) week = a;
					else if (song == null) song = a;
					else if (diff == null) diff = a;
			}
			i++;
		}

		if (song != null && song.trim().length > 0)
		{
			commandLineLaunch = {mod: mod, week: week, song: song, difficulty: diff};
			trace('Command-line launch requested: mod=$mod, week=$week, song=$song, diff=$diff');
		}
	}

	function printLaunchHelp():Void
	{
		Sys.println('');
		Sys.println('Kathy Engine - 命令行直启用法:');
		Sys.println('  KathyEngine.exe --mod "模组名" --week "周名" --song "曲目名" [--diff "难度"]');
		Sys.println('  KathyEngine.exe --play "模组名|周名|曲目名|难度"');
		Sys.println('  KathyEngine.exe "模组名" "周名" "曲目名" ["难度"]   (位置参数)');
		Sys.println('  说明: 未找到目标时会提示并返回 Freeplay。');
		Sys.println('');
	}
}

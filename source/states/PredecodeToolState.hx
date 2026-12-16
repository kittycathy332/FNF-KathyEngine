package states;

import flixel.FlxG;
import flixel.FlxSprite;
import flixel.FlxState;
import flixel.text.FlxText;
import flixel.util.FlxColor;
import flixel.math.FlxMath;
import backend.PredecodeCache;
import objects.CustomProgressBar;
import haxe.ui.Toolkit;
import haxe.ui.core.Screen;
import haxe.ui.components.Button;
import haxe.ui.components.CheckBox;
import haxe.ui.components.Label;
import haxe.ui.components.TextField;
import haxe.ui.containers.VBox;
import haxe.ui.constants.ScrollMode;
import haxe.ui.events.MouseEvent;
import haxe.ui.events.UIEvent;

#if sys
import sys.thread.Thread;
import sys.thread.Mutex;
import sys.io.File;
import sys.FileSystem;
import lime.graphics.Image;
import lime.utils.UInt8Array;
#end

/**
 * 游戏内「预解码图集」工具界面（GUI / 触屏版，多选）。
 *
 * 左侧：可滚动、可搜索的勾选清单，勾选多个模组/基础一起预解码；
 * 右侧：开始/清除/返回按钮 + CustomProgressBar（填充右端波浪边）+ 实时状态。
 * 用户主动把大图预先解码成 RGBA + zlib 缓存，运行时加载跳过缓慢的 libpng。
 */
class PredecodeToolState extends MusicBeatState
{
	#if sys
	static inline var MIN_PIXELS:Int = 1500 * 1500;
	static inline var FONT_SIZE:Int = 16;

	// ---- Flixel 视觉 ----
	var titleText:FlxText;
	var infoText:FlxText;
	var statusText:FlxText;
	var detailText:FlxText;
	var hintText:FlxText;
	var bar:CustomProgressBar;

	// ---- HaxeUI 控件 ----
	var uiComponents:Array<haxe.ui.core.Component> = [];
	var searchField:TextField = null;
	var listScroll:haxe.ui.containers.ScrollView = null;
	var listBox:VBox = null;
	var checkBoxes:Array<CheckBox> = [];
	var targetRoots:Array<String> = []; // 与 checkBoxes 平行：每项对应的资源根
	var toggleAllButton:Button = null;
	var backButton:Button = null;
	var enableButton:Button = null;
	var cancelButton:Button = null;
	var pauseButton:Button = null;

	// ---- 任务/线程 ----
	// 这些状态必须是 static：退出界面后解码线程仍在后台跑，重新进入是新实例，
	// 只有静态状态才能「接回」正在进行的任务并显示真实进度/控制按钮。
	static var jobs:Array<{key:String, file:String}> = [];
	static var jobMutex:Mutex = new Mutex();
	static var workerThread:Thread = null;
	static var workerRunning:Bool = false;

	static var progressMutex:Mutex = new Mutex();
	static var doneCount:Int = 0;
	static var totalCount:Int = 0;
	static var successCount:Int = 0;
	static var lastJob:String = '';
	static var finished:Bool = false;
	static var jobCancelled:Bool = false;
	static var jobPaused:Bool = false;

	static var started:Bool = false;
	static var startStamp:Float = 0;
	static var finishReported:Bool = false;

	// 通知栏 / 前台服务状态（仅 Android）
	// 进度不再由 Flixel update() 推送，而是写入契约文件，由 Java 前台服务轮询更新通知，
	// 这样切后台（渲染循环停止）后进度照样推进。
	static var notifActive:Bool = false;
	static var progressPath:String = '';
	static var controlPath:String = '';
	#end

	override function create()
	{
		var bg:FlxSprite = new FlxSprite().makeGraphic(FlxG.width, FlxG.height, FlxColor.fromRGB(18, 18, 28));
		add(bg);

		var accent:FlxSprite = new FlxSprite(0, 0).makeGraphic(FlxG.width, 6, 0xFF87CEEB);
		add(accent);

		titleText = new FlxText(0, 40, FlxG.width,
			Language.getWithFallback('predecode_tool_title', 'Atlas predecode tool'), 38);
		titleText.setFormat(Paths.font('unifont-18.0.01.otf'), 38, 0xFF87CEEB, CENTER);
		add(titleText);

		#if sys
		var st = PredecodeCache.stats();
		infoText = new FlxText(0, 96, FlxG.width,
			Language.getWithFallback('predecode_tool_cache', 'Cache: {0} files, {1} MB', ['${st.count}', '' + Math.round(st.bytes / 1048576)]), 20);
		infoText.setFormat(Paths.font('unifont-18.0.01.otf'), 20, 0xFFAAAAAA, CENTER);
		add(infoText);

		var rightX:Float = FlxG.width * 0.58;
		var rightW:Float = FlxG.width - rightX - 40;

		statusText = new FlxText(rightX, 470, rightW,
			Language.getWithFallback('predecode_tool_ready', 'Select targets, then press Start.'), 20);
		statusText.setFormat(Paths.font('unifont-18.0.01.otf'), 20, 0xFFB0FFC0, LEFT);
		add(statusText);

		detailText = new FlxText(rightX, 505, rightW, '', 15);
		detailText.setFormat(Paths.font('unifont-18.0.01.otf'), 15, 0xFF888888, LEFT);
		add(detailText);

		bar = new CustomProgressBar(0, 400, rightW, 28);
		bar.font = Paths.font('unifont-18.0.01.otf');
		bar.applyTheme(CustomProgressBar.THEME_BLUE_ARCHIVE);
		bar.setBorderEffect(true, 0xFFFFFFFF, 2);
		bar.setWaveEffect(true, 4, 1.5);
		bar.setPosition(rightX, 400);
		bar.setProgress(0, false);
		add(bar);

		hintText = new FlxText(0, FlxG.height - 34, FlxG.width,
			Language.getWithFallback('predecode_tool_hint_multi', 'Click checkboxes to pick targets. Drag the list to scroll.'), 15);
		hintText.setFormat(Paths.font('unifont-18.0.01.otf'), 15, 0xFF777777, CENTER);
		add(hintText);

		buildUI(rightX, rightW);

		// 接回后台任务：状态是 static，若离开界面时任务仍在跑，重新进入自动恢复显示
		initPaths();
		if (started && !finished)
		{
			showControlButtons();
			refreshPauseLabel();
		}
		#else
		var info:FlxText = new FlxText(0, 240, FlxG.width,
			Language.getWithFallback('predecode_tool_unavailable', 'Not available on this platform (requires filesystem).'), 22);
		info.setFormat(Paths.font('unifont-18.0.01.otf'), 22, FlxColor.WHITE, CENTER);
		add(info);
		addBackButtonOnly();
		#end

		super.create();
	}

	function initToolkit():Void
	{
		if (!Toolkit.initialized)
		{
			Toolkit.autoScale = false;
			Toolkit.init();
		}
	}

	function track(comp:haxe.ui.core.Component):haxe.ui.core.Component
	{
		uiComponents.push(comp);
		Screen.instance.addComponent(comp);
		return comp;
	}

	function uiStyle(size:Int = FONT_SIZE):String
	{
		return 'font-name: ' + Paths.font('unifont-18.0.01.otf') + '; font-size: ' + size + 'px;';
	}

	function makeLabel(text:String, size:Int, color:String):Label
	{
		var l:Label = new Label();
		l.text = text;
		l.styleString = uiStyle(size) + ' color: $color;';
		return l;
	}

	function makeButton(text:String, w:Float, h:Float, fn:Void->Void):Button
	{
		var b:Button = new Button();
		b.text = text;
		b.width = w; b.height = h;
		b.styleString = uiStyle(FONT_SIZE);
		b.allowFocus = false;
		b.registerEvent(MouseEvent.CLICK, function(_) fn());
		return b;
	}

	#if sys
	function buildUI(rightX:Float, rightW:Float):Void
	{
		initToolkit();

		var listX:Float = 40;
		var listW:Float = rightX - listX - 30;
		var topY:Float = 150;
		var listH:Float = FlxG.height - topY - 120;

		// ---------- 左侧：搜索 + 勾选清单 ----------
		var searchLbl:Label = makeLabel(Language.getWithFallback('predecode_tool_search_mods', 'Search'), FONT_SIZE, '#9C9CAA');
		searchLbl.width = 90; searchLbl.height = 34;
		searchLbl.x = listX; searchLbl.y = topY - 4;
		track(searchLbl);

		searchField = new TextField();
		searchField.width = listW - 100; searchField.height = 34;
		searchField.x = listX + 96; searchField.y = topY - 4;
		searchField.placeholder = Language.getWithFallback('predecode_tool_search', 'Search mods...');
		searchField.styleString = uiStyle() + ' padding: 3px 6px;';
		searchField.registerEvent(UIEvent.CHANGE, function(_) applyFilter());
		searchField.registerEvent(UIEvent.SUBMIT, function(_) searchField.focus = false);
		track(searchField);

		listScroll = new haxe.ui.containers.ScrollView();
		listScroll.width = listW; listScroll.height = listH;
		listScroll.x = listX; listScroll.y = topY + 38;
		listScroll.styleString = 'background-color: #101018; border-color: #3A3A4A; border-size: 1px;';
		listScroll.scrollMode = ScrollMode.INERTIAL;
		listBox = new VBox();
		listBox.width = listW - 22;
		listBox.styleString = 'padding: 4px; vertical-spacing: 3px;';
		listScroll.addComponent(listBox);
		track(listScroll);

		rebuildTargets();

		// 快捷按钮行（左侧清单下方）
		var quickY:Float = topY + 38 + listH + 10;
		var btnW:Float = (listW - 16) / 3;
		toggleAllButton = makeButton(Language.getWithFallback('predecode_tool_select_all', 'Select all'), btnW, 38, toggleAll);
		toggleAllButton.x = listX; toggleAllButton.y = quickY;
		track(toggleAllButton);

		var baseOnlyButton:Button = makeButton(Language.getWithFallback('predecode_tool_base_only', 'Base only'), btnW, 38, selectBaseOnly);
		baseOnlyButton.x = listX + btnW + 8; baseOnlyButton.y = quickY;
		track(baseOnlyButton);

		var allBtn:Button = makeButton(Language.getWithFallback('predecode_tool_all', 'All (base + mods)'), btnW, 38, selectAllTargets);
		allBtn.x = listX + (btnW + 8) * 2; allBtn.y = quickY;
		track(allBtn);

		// ---------- 右侧：开始 / 清除 / 返回 ----------
		var btnTop:Float = topY + 10;
		var startButton:Button = makeButton(Language.getWithFallback('predecode_tool_start', 'Start'), rightW, 54, startBuild);
		startButton.styleString = uiStyle(22) + ' background-color: #2E7D5B; color: #FFFFFF;';
		startButton.x = rightX; startButton.y = btnTop;
		track(startButton);

		var clearButton:Button = makeButton(Language.getWithFallback('predecode_tool_clear', 'Clear cache'), rightW, 50, clearCache);
		clearButton.styleString = uiStyle(22) + ' background-color: #8A3A3A; color: #FFFFFF;';
		clearButton.x = rightX; clearButton.y = btnTop + 64;
		track(clearButton);

		backButton = makeButton(Language.getWithFallback('predecode_tool_back', 'Back'), rightW, 46, close);
		backButton.x = rightX; backButton.y = FlxG.height - 92;
		track(backButton);
	}

	/** 建立候选目标（基础 + 各模组），默认全选 */
	function rebuildTargets():Void
	{
		checkBoxes = [];
		targetRoots = [];
		for (c in listBox.childComponents.copy()) listBox.removeComponent(c);

		// 关键：扫描根必须是平台正确的绝对路径。
		// Android 上 mods 在外部存储（Paths.mods()），assets 在应用私有目录（Sys.getCwd()），
		// 两者基准不同；用相对路径 'mods/...' 会指向 cwd 下不存在的目录，导致模组图一个都扫不到、
		// 瞬间"完成"却不生成缓存。桌面两处都在 cwd，Paths.mods()/Sys.getCwd() 同样正确。
		addTarget(Language.getWithFallback('predecode_tool_base', 'Base game'), Sys.getCwd() + 'assets/shared/images');
		for (m in Mods.getModDirectories())
			addTarget(Language.getWithFallback('predecode_tool_mod', 'Mod: {0}', [m]),
				Paths.mods(m) + '/images');
	}

	function addTarget(label:String, root:String):Void
	{
		var cb:CheckBox = new CheckBox();
		cb.text = label;
		cb.width = listBox.width - 12;
		cb.height = 30;
		cb.selected = true;
		cb.allowFocus = false;
		cb.styleString = uiStyle() + ' color: #DDDDDD;';
		listBox.addComponent(cb);
		checkBoxes.push(cb);
		targetRoots.push(root);
	}

	function applyFilter():Void
	{
		var q:String = searchField != null ? searchField.text : '';
		if (q == null) q = '';
		q = q.toLowerCase();
		for (i in 0...checkBoxes.length)
		{
			var visible:Bool = q.length == 0 || checkBoxes[i].text.toLowerCase().indexOf(q) >= 0;
			checkBoxes[i].hidden = !visible;
		}
	}

	function selectedCount():Int
	{
		var n:Int = 0;
		for (cb in checkBoxes) if (cb.selected) n++;
		return n;
	}

	function allSelected():Bool
	{
		return checkBoxes.length > 0 && selectedCount() == checkBoxes.length;
	}

	function toggleAll():Void
	{
		var toSelect:Bool = !allSelected();
		for (cb in checkBoxes) cb.selected = toSelect;
		refreshToggleLabel();
	}

	function selectBaseOnly():Void
	{
		for (i in 0...checkBoxes.length) checkBoxes[i].selected = (i == 0);
		refreshToggleLabel();
	}

	function selectAllTargets():Void
	{
		for (cb in checkBoxes) cb.selected = true;
		refreshToggleLabel();
	}

	function refreshToggleLabel():Void
	{
		if (toggleAllButton != null)
		{
			var all:Bool = allSelected();
			toggleAllButton.text = Language.getWithFallback(
				all ? 'predecode_tool_deselect_all' : 'predecode_tool_select_all',
				all ? 'Deselect all' : 'Select all');
		}
	}
	#end

	function addBackButtonOnly():Void
	{
		initToolkit();
		backButton = makeButton(Language.getWithFallback('predecode_tool_back', 'Back'), 200, 50, close);
		backButton.x = (FlxG.width - backButton.width) / 2;
		backButton.y = FlxG.height - 140;
		track(backButton);
	}

	override function update(elapsed:Float)
	{
		super.update(elapsed);
		#if sys
		if (started)
		{
			progressMutex.acquire();
			var d = doneCount;
			var t = totalCount;
			var s = successCount;
			var last = lastJob;
			var fin = finished;
			progressMutex.release();

			var ratio:Float = t > 0 ? d / t : 0;
			bar.setProgress(ratio);

			if (jobCancelled)
				statusText.text = Language.getWithFallback('predecode_tool_cancelled', 'Cancelled. Kept {0} cached files.', ['$s']);
			else if (jobPaused)
				statusText.text = Language.getWithFallback('predecode_tool_paused', 'Paused at {0} / {1}', ['$d', '$t']);
			else
				statusText.text = Language.getWithFallback('predecode_tool_progress', 'Processed {0} / {1}   (cached {2})', ['$d', '$t', '$s']);

			if (d > 0 && !fin && !jobPaused && !jobCancelled)
			{
				var elapsedSec:Float = haxe.Timer.stamp() - startStamp;
				var remainSec:Float = (t - d) * (elapsedSec / d);
				detailText.text = (last.length > 0 ? last + '\n' : '')
					+ Language.getWithFallback('predecode_tool_eta', 'Est. {0}s left', ['' + Math.ceil(remainSec)]);
			}
			else detailText.text = last;

			if ((fin || jobCancelled) && !finishReported)
			{
				finishReported = true;
				started = false;
				hideControlButtons();
				if (jobCancelled)
				{
					bar.reset();
					detailText.text = '';
				}
				else
				{
					bar.complete();
					statusText.text = Language.getWithFallback('predecode_tool_done', 'Done. Enable "Use predecoded cache" in Graphics settings.');
					detailText.text = '';
					showEnableButton();
				}
				// Android：完成/取消标记已由解码线程写入进度文件，前台服务读到后自行收尾。
			}
			return;
		}
		if (controls.BACK) close();
		#end
	}

	#if sys
	/** 初始化进度/控制契约文件路径（幂等） */
	function initPaths():Void
	{
		if (progressPath.length == 0)
		{
			var root:String = PredecodeCache.getCacheRoot();
			progressPath = root + 'predecode_progress.txt';
			controlPath = root + 'predecode_control.txt';
		}
	}

	/**
	 * 写进度契约文件（Android 由 Java 前台服务轮询；桌面仅作状态记录）。
	 * 格式：done|total|percent|finished|status|lastKey
	 *   status = running | paused | cancelled | done
	 * 由解码线程直接调用，纯文件写入、不碰 JNI，后台线程安全。
	 */
	function writeProgressFile(done:Int, total:Int, status:String, last:String):Void
	{
		if (progressPath.length == 0) return;
		try
		{
			var pct:Int = total > 0 ? Std.int(done * 100 / total) : 0;
			var safeLast:String = StringTools.replace(last, '|', '_');
			var fin:Bool = (status == 'done' || status == 'cancelled');
			File.saveContent(progressPath, done + '|' + total + '|' + pct + '|' + (fin ? '1' : '0') + '|' + status + '|' + safeLast);
		}
		catch (e:Dynamic) {}
	}

	/** 写控制命令（none/pause/resume/cancel）。前端按钮与通知按钮都走这里。 */
	function writeControl(cmd:String):Void
	{
		if (controlPath.length == 0) return;
		try File.saveContent(controlPath, cmd) catch (e:Dynamic) {}
	}

	/** 读取并消费一条控制命令：读完立即复位为 none，避免重复触发。 */
	function consumeControl():String
	{
		var cmd:String = 'none';
		try
		{
			if (FileSystem.exists(controlPath))
			{
				cmd = StringTools.trim(File.getContent(controlPath));
				if (cmd != 'pause' && cmd != 'resume' && cmd != 'cancel') cmd = 'none';
				if (cmd != 'none') File.saveContent(controlPath, 'none');
			}
		}
		catch (e:Dynamic) {}
		return cmd;
	}

	#if android
	function startForegroundService():Void
	{
		try
		{
			initPaths();
			writeProgressFile(0, 0, 'running', '');
			writeControl('none');
			var title:String = Language.getWithFallback('predecode_tool_notif_title', 'Atlas predecode');
			mobile.backend.MobileUtil.startPredecodeService(progressPath, title);
			notifActive = true;
		}
		catch (e:Dynamic) { trace('[PredecodeTool] startForegroundService failed: ' + e); }
	}

	function stopForegroundService():Void
	{
		mobile.backend.MobileUtil.stopPredecodeService();
		notifActive = false;
	}
	#end

	/** 运行中显示取消/暂停按钮（接回任务时也会调用） */
	function showControlButtons():Void
	{
		initToolkit();
		var rightX:Float = FlxG.width * 0.58;
		var rightW:Float = FlxG.width - rightX - 40;
		var btnW:Float = (rightW - 12) / 2;
		// y=560：在详情文本(y=505,两行约到545)与返回按钮(y=628)之间，避免重叠。
		// 完成时的 enableButton 也用 560，但两者互斥（完成时控制按钮已隐藏），不冲突。
		var btnY:Float = 560;

		if (cancelButton == null)
		{
			cancelButton = makeButton(Language.getWithFallback('predecode_tool_cancel', 'Cancel'), btnW, 40, function() requestCancel());
			cancelButton.styleString = uiStyle() + ' background-color: #8A3A3A; color: #FFFFFF;';
			cancelButton.x = rightX; cancelButton.y = btnY;
			track(cancelButton);
		}
		if (pauseButton == null)
		{
			pauseButton = makeButton('', btnW, 40, function() requestTogglePause());
			pauseButton.styleString = uiStyle() + ' background-color: #2E6E9E; color: #FFFFFF;';
			pauseButton.x = rightX + btnW + 12; pauseButton.y = btnY;
			track(pauseButton);
		}
	}

	function hideControlButtons():Void
	{
		for (b in [cancelButton, pauseButton])
		{
			if (b != null)
			{
				try Screen.instance.removeComponent(b) catch (e:Dynamic) {}
				uiComponents.remove(b);
				try b.destroy() catch (e:Dynamic) {}
			}
		}
		cancelButton = null;
		pauseButton = null;
	}

	function refreshPauseLabel():Void
	{
		if (pauseButton != null)
			pauseButton.text = Language.getWithFallback(
				jobPaused ? 'predecode_tool_resume' : 'predecode_tool_pause',
				jobPaused ? 'Resume' : 'Pause');
	}

	/** 前端取消：写控制文件 + 立即反映到静态状态 */
	function requestCancel():Void
	{
		if (!started || finished) return;
		writeControl('cancel');
		jobCancelled = true;
		hideControlButtons();
	}

	/** 前端暂停/继续：写控制文件 + 立即反映到静态状态 */
	function requestTogglePause():Void
	{
		if (!started || finished) return;
		if (jobPaused)
		{
			writeControl('resume');
			jobPaused = false;
		}
		else
		{
			writeControl('pause');
			jobPaused = true;
		}
		refreshPauseLabel();
	}

	function showEnableButton():Void
	{
		if (enableButton != null) return;
		enableButton = makeButton(Language.getWithFallback('predecode_tool_enable', 'Enable cache setting'), 300, 50, function() {
			options.OptionsState.openSubStateOnEnter = 'graphics';
			MusicBeatState.switchState(new options.OptionsState());
		});
		enableButton.styleString = uiStyle() + ' background-color: #2E6E9E; color: #FFFFFF;';
		enableButton.x = FlxG.width * 0.58 + (FlxG.width - FlxG.width * 0.58 - 40 - 300) / 2;
		enableButton.y = 560;
		track(enableButton);
	}

	function clearCache()
	{
		var n:Int = PredecodeCache.clearAll();
		statusText.text = Language.getWithFallback('predecode_tool_cleared', 'Cleared {0} cache files.', ['' + n]);
		detailText.text = '';
		bar.reset();
		#if android
		if (notifActive) stopForegroundService();
		#end
		if (enableButton != null) { Screen.instance.removeComponent(enableButton); uiComponents.remove(enableButton); enableButton.destroy(); enableButton = null; }
	}

	function startBuild()
	{
		if (workerRunning) return;
		var count:Int = selectedCount();
		if (count <= 0)
		{
			statusText.text = Language.getWithFallback('predecode_tool_none_selected', 'No targets selected.');
			return;
		}
		initPaths();
		// 关键：所有任务状态必须在主线程「立即」重置。
		// 之前 finished=false 放在后台线程扫描完成后才设，而扫描 4700 张图要几秒，
		// 期间 update() 读到上一次任务残留的 finished=true，导致进度条瞬间 100%
		// 并把 started 误置 false——重进界面就显示「选择目标后点击开始」，进度不再刷新。
		progressMutex.acquire();
		finished = false;
		doneCount = 0; totalCount = 0; successCount = 0;
		lastJob = ''; jobCancelled = false; jobPaused = false;
		progressMutex.release();
		started = true;
		finishReported = false;
		startStamp = haxe.Timer.stamp();
		writeControl('none');
		#if android
		// 通知权限：无权限时请求一次，但不阻塞预解码任务
		if (!mobile.backend.MobileUtil.hasNotificationPermission())
			mobile.backend.MobileUtil.requestNotificationPermission();
		// 启动前台保活服务：切后台后由它驱动通知并保活解码线程
		startForegroundService();
		#else
		writeProgressFile(0, 0, 'running', '');
		#end
		statusText.text = Language.getWithFallback('predecode_tool_scanning', 'Scanning images...');
		detailText.text = '';
		bar.reset();
		showControlButtons();
		refreshPauseLabel();

		if (enableButton != null) { Screen.instance.removeComponent(enableButton); uiComponents.remove(enableButton); enableButton.destroy(); enableButton = null; }

		// 快照当前勾选的根，避免线程运行期间 UI 变化影响
		var roots:Array<String> = [];
		for (i in 0...checkBoxes.length) if (checkBoxes[i].selected) roots.push(targetRoots[i]);

		workerRunning = true;
		Thread.create(() -> {
			var found = scanJobs(roots);
			jobMutex.acquire(); jobs = found; jobMutex.release();
			// 状态已在 startBuild 主线程重置，这里只更新扫描到的总数
			progressMutex.acquire();
			totalCount = found.length;
			progressMutex.release();
			writeProgressFile(0, found.length, 'running', '');

			// 扫描阶段也可能被取消（found 很大时扫描本身有耗时）
			if (consumeControl() == 'cancel')
			{
				workerRunning = false;
				jobCancelled = true;
				progressMutex.acquire(); finished = true; progressMutex.release();
				writeProgressFile(0, 0, 'cancelled', '');
				return;
			}

			if (found.length == 0)
			{
				workerRunning = false;
				progressMutex.acquire(); finished = true; progressMutex.release();
				writeProgressFile(0, 0, 'done', '');
				return;
			}

			for (job in found)
			{
				// 每个 job 前检查控制命令：暂停则原地等待（仍响应 cancel/resume）
				var cmd:String = consumeControl();
				if (cmd == 'cancel')
				{
					jobCancelled = true;
					break;
				}
				if (cmd == 'pause')
				{
					jobPaused = true;
					writeProgressFile(doneCount, totalCount, 'paused', lastJob);
					while (true)
					{
						Sys.sleep(0.2);
						var c:String = consumeControl();
						if (c == 'resume') { jobPaused = false; break; }
						if (c == 'cancel') { jobCancelled = true; break; }
					}
					if (jobCancelled) break;
					writeProgressFile(doneCount, totalCount, 'running', lastJob);
				}

				processJob(job);
				progressMutex.acquire();
				doneCount++;
				lastJob = job.key;
				var dc = doneCount;
				var tc = totalCount;
				progressMutex.release();
				writeProgressFile(dc, tc, 'running', job.key);
			}

			workerRunning = false;
			progressMutex.acquire(); finished = true; progressMutex.release();
			// 取消保留已生成的缓存：写 cancelled 状态，done 用实际完成数
			progressMutex.acquire(); var finalDone = doneCount; progressMutex.release();
			writeProgressFile(finalDone, totalCount, jobCancelled ? 'cancelled' : 'done', '');
		});
	}

	/** 扫描所有选中根下的 PNG */
	function scanJobs(roots:Array<String>):Array<{key:String, file:String}>
	{
		var out:Array<{key:String, file:String}> = [];
		for (root in roots)
		{
			try collectPngs(root, root, out) catch (e:Dynamic) {}
		}
		return out;
	}

	function collectPngs(root:String, dir:String, out:Array<{key:String, file:String}>)
	{
		if (!FileSystem.exists(dir) || !FileSystem.isDirectory(dir)) return;
		for (name in FileSystem.readDirectory(dir))
		{
			var full:String = dir + '/' + name;
			if (FileSystem.isDirectory(full)) collectPngs(root, full, out);
			else if (StringTools.endsWith(name.toLowerCase(), '.png'))
			{
				var rel:String = StringTools.replace(full.substr(root.length + 1), '\\', '/');
				var key:String = 'images/' + rel;
				if (!PredecodeCache.hasValidCache(key, full)) out.push({key: key, file: full});
			}
		}
	}

	function processJob(job:{key:String, file:String})
	{
		try
		{
			var img:Image = Image.fromFile(job.file);
			if (img == null || img.buffer == null || img.width * img.height < MIN_PIXELS) return;

			var buf = img.buffer;
			var src:UInt8Array = buf.data;
			var needSwap:Bool = buf.format != lime.graphics.PixelFormat.RGBA32;
			var total:Int = buf.width * buf.height * 4;
			var bytes = haxe.io.Bytes.alloc(total);
			if (needSwap)
			{
				for (i in 0...Std.int(total / 4))
				{
					bytes.set(i * 4 + 0, src[i * 4 + 2]);
					bytes.set(i * 4 + 1, src[i * 4 + 1]);
					bytes.set(i * 4 + 2, src[i * 4 + 0]);
					bytes.set(i * 4 + 3, src[i * 4 + 3]);
				}
			}
			else for (i in 0...total) bytes.set(i, src[i]);

			if (PredecodeCache.save(job.key, job.file, buf.width, buf.height, bytes))
			{
				progressMutex.acquire(); successCount++; progressMutex.release();
			}
		}
		catch (e:Dynamic) trace('[PredecodeTool] failed ${job.file}: $e');
	}
	#end

	function close()
	{
		// 不主动停前台服务：若任务仍在跑，让它继续在后台完成（进度文件 + 服务自管理）。
		// 服务读到 finished 标记后会自行收起通知并 stopSelf。
		for (c in uiComponents)
		{
			try Screen.instance.removeComponent(c) catch (e:Dynamic) {}
		}
		uiComponents = [];
		options.OptionsState.openSubStateOnEnter = 'tools';
		MusicBeatState.switchState(new options.OptionsState());
	}

	override function destroy()
	{
		// 同上：界面销毁不中断后台服务；仅 UI 组件清理。
		for (c in uiComponents)
		{
			try Screen.instance.removeComponent(c) catch (e:Dynamic) {}
			try c.destroy() catch (e:Dynamic) {}
		}
		uiComponents = [];
		super.destroy();
	}
}

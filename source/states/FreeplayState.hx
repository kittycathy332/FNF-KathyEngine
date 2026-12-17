package states;

import backend.WeekData;
import backend.Highscore;
import backend.Song;
import backend.SongMetadata;
import backend.FreeplayCategory;
import backend.Conductor;
import objects.HealthIcon;
import objects.MusicPlayer;
import options.GameplayChangersSubstate;
import substates.ResetScoreSubState;
import flixel.math.FlxMath;
import flixel.util.FlxColor;
import flixel.util.FlxDestroyUtil;
import flixel.tweens.FlxTween;
import flixel.input.gamepad.FlxGamepadInputID;
import openfl.utils.AssetType;
import openfl.utils.Assets;
import flash.media.Sound;
import haxe.Json;
import haxe.ui.Toolkit;
import haxe.ui.core.Screen;
import haxe.ui.components.Label;
import haxe.ui.components.TextField;
import haxe.ui.containers.HBox;
import haxe.ui.events.UIEvent;
import backend.ui.FreeplaySkewButton;
import backend.ui.PsychUIRadioGroup;
import backend.ui.PsychUIButton;
import backend.ui.FreeplayTabBar;
import states.editors.content.Prompt;
import flixel.ui.FlxButton;
import flixel.graphics.frames.FlxTileFrames;
import flixel.math.FlxPoint;
#if FEATURE_FILESYSTEM
import sys.FileSystem;
import sys.io.File;
import backend.Mods;
import android.FlxVirtualPad;
#end

class FreeplayState extends MusicBeatState
{
	public static var isFreeplayPlayingMusic:Bool = false;

	// 谱面数据缓存：避免试听和进入游戏时重复加载同一谱面
	private static var _songDataCache:Map<String, SwagSong> = new Map();
	private static var _songPathCache:Map<String, String> = new Map();
	// LRU 访问顺序：最近一次访问的 key 在队尾，超限时淘汰队首，限制单次会话内谱面缓存常驻量
	private static var _songCacheLRU:Array<String> = [];
	private static inline var SONG_CACHE_MAX:Int = 60;
	// 音频 mod 目录缓存：避免每次按空格时重复扫描所有 mod 目录
	private static var _audioModCache:Map<String, String> = new Map();
	// 当前试听加载过的音频绝对路径：停止试听/切换曲目时据此释放缓存，
	// 避免"换着听 N 首歌"时 Inst/Vocals 永久累积在 currentTrackedSounds。
	private static var _previewSoundFiles:Array<String> = [];

	// 记录某 key 最近被访问/写入，并淘汰超出上限的最久未用项
	private static function touchSongCache(key:String):Void
	{
		var idx:Int = _songCacheLRU.indexOf(key);
		if (idx >= 0) _songCacheLRU.splice(idx, 1);
		_songCacheLRU.push(key);
		while (_songCacheLRU.length > SONG_CACHE_MAX)
		{
			var evict:String = _songCacheLRU.shift();
			_songDataCache.remove(evict);
			_songPathCache.remove(evict);
		}
	}

	// 后台预解析：在玩家还在浏览列表时就把选中曲目的谱面 JSON 解析好，
	// 这样按下确认键时不需要在主线程做 File.getContent + Json.parse，避免掉帧卡顿。
	// 采用“单个常驻工作线程 + 任务队列”取代原来“每首歌新建一个线程”的方式，
	// 避免频繁创建/销毁 OS 线程带来的开销与 GC（原来每首歌都会 spawn 一个短命线程，
	// 在歌曲较多时会造成不定时卡顿）。
	#if (sys && FEATURE_FILESYSTEM)
	private static var _prefetchMutex:sys.thread.Mutex = new sys.thread.Mutex();
	private static var _prefetchDone:Map<String, SwagSong> = new Map(); // 仅在持锁时访问
	private static var _prefetchBusy:Map<String, Bool> = new Map(); // 仅主线程访问
	private static var _prefetchFailed:Map<String, Bool> = new Map(); // 解析失败标记：避免每帧反复重试同一首

	// 任务队列：主线程投递，工作线程消费（用独立锁保护，避免与 _prefetchMutex 互相阻塞）
	private static var _prefetchQueueMutex:sys.thread.Mutex = new sys.thread.Mutex();
	private static var _prefetchQueue:Array<{key:String, path:String, poop:String}> = new Array();
	private static var _prefetchWorker:sys.thread.Thread = null;
	private static var _prefetchWorkerRunning:Bool = false;
	#end

	// 把后台线程解析好的谱面并入主缓存（只在主线程调用）
	private static function drainPrefetched():Void
	{
		#if (sys && FEATURE_FILESYSTEM)
		_prefetchMutex.acquire();
		for (key => data in _prefetchDone)
		{
			_prefetchBusy.remove(key);
			if (data != null && !_songDataCache.exists(key))
			{
				_songDataCache.set(key, data);
				touchSongCache(key);
			}
			else if (data == null)
				_prefetchFailed.set(key, true); // 解析失败：标记后不再反复重试
		}
		_prefetchDone.clear();
		_prefetchMutex.release();
		#end
	}

	// 懒启动一个常驻后台线程，循环消费 _prefetchQueue。
	// 空闲时短暂 sleep 让出 CPU，避免忙等占满核心；销毁时由 destroy() 置
	// _prefetchWorkerRunning=false 让线程在下一轮循环退出。
	private static function startPrefetchWorker():Void
	{
		#if (sys && FEATURE_FILESYSTEM)
		if (_prefetchWorker != null)
			return;

		_prefetchWorkerRunning = true;
		_prefetchWorker = sys.thread.Thread.create(() ->
		{
			while (_prefetchWorkerRunning)
			{
				var job:{key:String, path:String, poop:String} = null;
				_prefetchQueueMutex.acquire();
				if (_prefetchQueue.length > 0)
					job = _prefetchQueue.shift();
				_prefetchQueueMutex.release();

				if (job != null)
				{
					var parsed:SwagSong = null;
					try
					{
						var raw:String = File.getContent(job.path);
						Song.memDiag('[prefetch线程] ' + job.poop + ' 文件读入 ' + Math.round(raw.length / 1048576) + 'MB');
						parsed = Song.parseJSON(raw, job.poop);
						Song.memDiag('[prefetch线程] ' + job.poop + ' parse完成，放入缓存前');
					}
					catch (e:Dynamic)
					{
						parsed = null;
					}

					_prefetchMutex.acquire();
					_prefetchDone.set(job.key, parsed);
					_prefetchMutex.release();

					Sys.sleep(0.003);
				}
				else
				{
					Sys.sleep(0.05); // 空闲时让出 CPU，避免忙等
				}
			}
		});
		#end
	}

	// 获取缓存的谱面数据，若不存在则加载并缓存
	private static function getCachedSongData(folder:String, poop:String, songLowercase:String):SwagSong
	{
		drainPrefetched();

		var cacheKey:String = folder + '_' + poop;
		var songData:SwagSong = _songDataCache.get(cacheKey);
		if (songData != null)
			touchSongCache(cacheKey);
		if (songData == null)
		{
			// Song.loadFromJson 内部已内置 Normal 难度兼容：
			// 无后缀谱面缺失时，回退尝试 -normal / 忽略大小写 / 已知拼写错误（如 -nuormal）变体。
			songData = Song.loadFromJson(poop, songLowercase);
			if (songData != null)
			{
				_songDataCache.set(cacheKey, songData);
				_songPathCache.set(cacheKey, Song.chartPath);
				touchSongCache(cacheKey);
			}
			return songData;
		}

		// 命中缓存时同样要重新应用全局状态，否则 PlayState.SONG 还停留在上一次加载的谱面
		return Song.applyChart(songData, songLowercase, _songPathCache.get(cacheKey));
	}

	/**
	 * 真正执行"选中曲目 → 进游戏"的加载流程。
	 * 从 ACCEPT 分支抽出，是为了在需要转谱时先渲染一行提示、下一帧再调用本函数。
	 * 转谱（Song.loadFromJson → parseJSON → convert）是同步阻塞的，调用期间主线程会停住。
	 */
	private function loadSelectedSongNow(songLowercase:String, poop:String):Void
	{
		try
		{
			var songData:SwagSong = getCachedSongData(songs[curSelected].folder, poop, songLowercase);

			if (songData == null)
			{
				missingText.text = getChartMissingMessage(poop);
				missingText.screenCenter(Y);
				missingText.visible = true;
				missingTextBG.visible = true;
				FlxG.sound.play(Paths.sound('cancelMenu'));
				return;
			}

			PlayState.isStoryMode = false;
			PlayState.storyDifficulty = curDifficulty;
			trace('CURRENT WEEK: ' + WeekData.getWeekFileName());
		}
		catch (e:haxe.Exception)
		{
			var errorStr:String = e.message;
			if (errorStr.contains('There is no TEXT asset with an ID of'))
				errorStr = 'Missing file: ' + errorStr.substring(errorStr.indexOf(songLowercase), errorStr.length - 1);
			else
				errorStr += '\n\n' + e.stack;

			missingText.text = 'ERROR WHILE LOADING CHART:\n$errorStr';
			missingText.screenCenter(Y);
			missingText.visible = true;
			missingTextBG.visible = true;
			FlxG.sound.play(Paths.sound('cancelMenu'));
			return;
		}

		@:privateAccess
		if (PlayState._lastLoadedModDirectory != Mods.currentModDirectory)
		{
			var __fgT0:Float = Sys.time();
			Paths.freeGraphicsFromMemory();
			trace('[Freeplay] freeGraphicsFromMemory: ' + Math.round((Sys.time() - __fgT0) * 1000) + 'ms');
		}
		#if desktop
		FlxG.mouse.visible = false;
		#end
		var __prepT0:Float = Sys.time();
		LoadingState.prepareToSong();
		trace('[Freeplay] prepareToSong: ' + Math.round((Sys.time() - __prepT0) * 1000) + 'ms');
		LoadingState.loadAndSwitchState(new PlayState());
		if (!ClientPrefs.data.loadingScreen) FlxG.sound.music.stop();
		stopMusicPlay = true;

		destroyFreeplayVocals();
		#if (MODS_ALLOWED && DISCORD_ALLOWED)
		DiscordClient.loadModRPC();
		#end
	}

	// 谱面加载失败时的两行错误文案：第一行主错误，第二行列出实际尝试过的文件名
	static function getChartMissingMessage(poop:String):String
	{
		var tried:Array<String> = [];
		for (p in Song.lastTriedChartPaths)
		{
			var idx:Int = p.lastIndexOf('/');
			var idx2:Int = p.lastIndexOf('\\');
			if (idx2 > idx) idx = idx2;
			tried.push(idx >= 0 ? p.substr(idx + 1) : p);
		}
		if (tried.length == 0) tried.push(poop);
		return 'ERROR: Could not load chart file: $poop\n(Tried: ${tried.join(', ')})';
	}

	// 当前想要预解析的曲目 key，以及停留多久后才真正开始预解析（避免快速滚动列表时狂开线程）
	var prefetchKey:String = null;
	var prefetchDelay:Float = 0;
	// 上一次计算 prefetchKey 时的选中项/难度/列表版本：三者没变就不必每帧重新拼接字符串（减少 GC）
	private var _prefetchSel:Int = -9999;
	private var _prefetchDiff:Int = -9999;
	private var _prefetchVer:Int = -1;
	// 与 prefetchKey 对应的谱面名，避免每帧重新计算
	private var _prefetchPoop:String = null;
	private var _prefetchSongPath:String = null;
	// 列表内容版本号：筛选/切区重建列表时自增，用于让预解析缓存失效
	private var _listVersion:Int = 0;
	private static inline var PREFETCH_DELAY:Float = 1.0;
	// 每帧预热图标数量上限：把“滚动时才加载纹理”的开销摊到空闲帧，
	// 同时让可见窗口在被滚到后能较快填充满，减少图标缺帧。
	// PNG 解码在移动端是重操作，快速滚动时保持 1 张/帧，避免连续掉帧。
	private static inline var ICON_WARM_PER_FRAME:Int = 1;
	// 选中曲目上下各显示/预热多少个小图标（共 ±ICON_RADIUS）
	private static inline var ICON_RADIUS:Int = 8;

	function updateChartPrefetch(elapsed:Float):Void
	{
		#if (sys && FEATURE_FILESYSTEM)
		// 后台谱面预解析已停用（2026-11-16）：
		// 快速滚动时工作线程持续 Song.parseJSON + convert()，每个 SwagSong 含海量 Note 对象，
		// 把这些存活对象塞进与主线程共享的 GC 堆，导致 mark 阶段从几百 ms 恶化到秒级，
		// 实测 Max Stall 达 26.8 秒。改为只在确定游玩（按回车）时才同步解析 + 转谱，
		// 并由 convertingText 显示进度，避免玩家误以为卡死。
		// 保留 drainPrefetched() 是为了消化停药前已入队的任务；之后不再投递新任务。
		// worker 从未启动过时 _prefetchDone 恒空，跳过以免每帧白拿两把锁 + 空遍历。
		if (_prefetchWorkerRunning) drainPrefetched();
		#if false
		if (player.playingMusic || songs.length == 0 || curDifficulty < 0 || curSelected < 0 || curSelected >= songs.length)
			return;

		var cacheKey:String = prefetchKey;
		if (curSelected != _prefetchSel || curDifficulty != _prefetchDiff || _prefetchVer != _listVersion)
		{
			_prefetchSel = curSelected;
			_prefetchDiff = curDifficulty;
			_prefetchVer = _listVersion;

			var meta:SongMetadata = songs[curSelected];
			var songLowercase:String = Paths.formatToSongPath(meta.songName);
			var poop:String = Highscore.formatSong(songLowercase, curDifficulty);
			cacheKey = meta.folder + '_' + poop;

			_prefetchPoop = poop;
			_prefetchSongPath = songLowercase;
			prefetchKey = cacheKey;
			prefetchDelay = PREFETCH_DELAY;
			return;
		}

		if (cacheKey == null || prefetchDelay <= 0)
			return;

		prefetchDelay -= elapsed;
		if (prefetchDelay > 0)
			return;
		prefetchDelay = 0;

		if (_songDataCache.exists(cacheKey) || _prefetchBusy.exists(cacheKey) || _prefetchFailed.exists(cacheKey))
			return;

		// 路径解析必须留在主线程（依赖 Mods.currentModDirectory 等全局状态）。
		// getChartPath 内部已包含 Normal 难度（-normal / 忽略大小写 / 拼写错误）的兼容回退。
		var path:String = Song.getChartPath(_prefetchPoop, _prefetchSongPath);
		if (path == null || !FileSystem.exists(path))
			return; // 无文件（含打包进 assets 的谱面），跳过预取，走同步加载分支

		_prefetchBusy.set(cacheKey, true);
		_songPathCache.set(cacheKey, path);

		// 把任务投到队列，交给常驻工作线程处理（不在主线程新建线程）
		_prefetchQueueMutex.acquire();
		_prefetchQueue.push({key: cacheKey, path: path, poop: _prefetchPoop});
		_prefetchQueueMutex.release();
		startPrefetchWorker();
		#end // #if false - 后台谱面预解析停用
		#end
	}

	var songs:Array<SongMetadata> = [];
	var songsFull:Array<SongMetadata> = []; // 全部曲目（筛选前的完整列表）

	// ===== Freeplay 分区（按 JSON 配置把歌曲分到不同 Tab）=====
	private static final CATEGORY_ALL_ID:String = '__freeplay_all__';
	private static final CATEGORY_UNCAT_ID:String = '__freeplay_uncategorized__';
	private var categoryList:Array<FreeplayCategory> = []; // 与 categorySongs 一一对应，索引 0 恒为“全部”
	private var categorySongs:Array<Array<SongMetadata>> = [];
	private var curCategory:Int = 0;
	private var categoryPrefsDirty:Bool = false; // 分区变动后延迟到离开 Freeplay 时再写存档
	private var listFade:Float = 1; // 切区淡入（0→1），乘到列表与图标的透明度上

	// 顶部：第一行固定分区（全部/未分类）+ 曲目筛选框，第二行自定义分区；高分面板占右上角
	private static final TOP_BAR_X:Int = 12;
	/**
	 * 顶部整条 Tab 栏的纵向偏移。
	 * 移动端屏幕最上沿容易被状态栏/圆角/刘海占掉，手指在贴边位置也更容易点偏，
	 * 所以移动端把第一行（含搜索框、分区编辑按钮与高分面板）整体下移一点。
	 */
	#if mobile
	private static final TOP_BAR_OFFSET_Y:Int = 16;
	#else
	private static final TOP_BAR_OFFSET_Y:Int = 0;
	#end
	private static final TAB_ROW_Y:Int = 6 + TOP_BAR_OFFSET_Y;
	private static final TAB_ROW_H:Int = 34;
	private static final TOP_ROW_GAP:Int = 6;
	private static final CUSTOM_ROW_Y:Int = TAB_ROW_Y + TAB_ROW_H + TOP_ROW_GAP;
	private static final SEARCH_ROW_Y:Int = TAB_ROW_Y + 3; // 与第一行卡片垂直居中
	private static final SEARCH_BOX_H:Int = 28;
	/** 搜索框右侧的分区编辑按钮宽度（触屏没有 TAB 键时用） */
	private static final EDIT_BTN_W:Int = 96;
	private static final SEARCH_GAP:Int = 10;
	private static final PANEL_GAP:Int = 8;
	private static final TOP_FONT_SIZE:Int = 16; // 顶部 Tab 栏与搜索框字号
	private var fixedTabBar:FreeplayTabBar = null; // 第一行：全部 / 未分类
	private var customTabBar:FreeplayTabBar = null; // 第二行：自定义分区
	private var haxeSearchBox:HBox = null;
	private var haxeSearchField:TextField = null;
	private var categoryEditButton:FreeplaySkewButton = null; // 第一行末尾的分区编辑入口（触屏可用，斜切卡片样式）
	private var categoryEditor:FreeplayCategoryEditor = null; // 分区编辑器（非 null 表示正打开）
	private var _suppressSearchChange:Bool = false; // 重建顶栏时回填搜索文字，避免重复触发筛选
	private var topBarWidth:Float = 0; // 上次布局宽度，窗口尺寸变化后重新摆放
	private var highscoreLeft:Float = -1000; // 高分面板左边界，自定义分区行按它避让
	private var lastLayoutPanelLeft:Float = -1000;

	// 移动端 Tab 栏横向拖动由 FreeplayTabBar 内部实现

	var selector:FlxText;

	private static var curSelected:Int = 0;

	var lerpSelected:Float = 0;
	var curDifficulty:Int = -1;

	private static var lastDifficultyName:String = Difficulty.getDefault();

	var scoreBG:FlxSprite;
	var scoreText:FlxText;
	var diffText:FlxText;
	var modText:FlxText; // 当前选中模组名称（显示在最高分数下方、选中难度上方）
	var lerpScore:Int = 0;
	var lerpRating:Float = 0;
	var intendedScore:Int = 0;
	var intendedRating:Float = 0;

	private var grpSongs:FlxTypedGroup<Alphabet>;
	private var grpIcons:FlxTypedGroup<HealthIcon>;
	private var curPlaying:Bool = false;

	private var iconArray:Array<HealthIcon> = null;
	private var iconLoadStatus:Array<Bool> = []; // 记录每个图标是否已加载（创建失败也标记，避免每帧重试）
	// songTextArray[i] = songs[i] 的菜单条目：按需创建，未创建的为 null。
	// 进入 Freeplay 时不再一次性把整张列表（1000+ 首）建出来。
	private var songTextArray:Array<Alphabet> = [];
	// 单帧最多创建的文本行数：滚动/跳转时按需创建，把开销摊到多帧，避免整页跳转一次性卡顿。
	// 每行 Alphabet 都要为每个字母做一次图集前缀扫描，快速滚动时这一项是主要的单帧耗时来源，
	// 因此压到 4：一屏（±_drawDistance）仍能在两帧内填满，但单帧尖峰减半。
	private static inline var TEXT_CREATE_PER_FRAME:Int = 4;
	// 帧级创建预算（2026-11-20）：updateVisibleItems 一帧内会被 changeSelection 和 updateTexts
	// 各调用一次（快速滚动时 changeSelection 甚至一帧多次），原实现的 created/iconCreated 是
	// 函数内局部变量，每次调用从 0 重置，预算被放大 2~3 倍。改为帧级共享计数器，在 update()
	// 开头归零，保证无论一帧调用几次，单帧最多仍只创建 TEXT_CREATE_PER_FRAME 行。
	private var _frameTextCreated:Int = 0;
	private var _frameIconCreated:Int = 0;
	// 远距离回收：离选中项超过该行数的条目会被移除并置空，内存不随浏览时长/曲库规模增长
	private static inline var RECYCLE_DISTANCE:Int = 40;
	private static inline var RECYCLE_PER_FRAME:Int = 24;
	private var _recycleCursor:Int = 0;

	// 图标纹理回收：key = FlxGraphic key，value = 当前仍引用该纹理的存活图标数量（多首曲子可能共用同一角色图标）。
	// 只保留最近 ICON_TEXTURE_CAP 张图标纹理，超出的在无人引用时立即销毁。
	// 原实现里图标纹理被 'freeplay' tag 钉在 dumpExclusions 中直到退出状态，
	// 快速滚动浏览几百首就会让纹理只增不减，最终触发一次长时间 GC 停顿。
	private var _iconTexRefs:Map<String, Int> = new Map();
	private var _iconTexLRU:Array<String> = [];
	private static inline var ICON_TEXTURE_CAP:Int = 48;
	// 图标对象本身的回收距离（比文本更近）：只保留选中项附近这么多行的小图标
	private static inline var ICON_RECYCLE_DISTANCE:Int = 14;
	// 单次回收最多释放的纹理数量，避免一帧内连续 dispose 大量 GPU 纹理造成新的卡顿
	private static inline var ICON_RELEASE_PER_TRIM:Int = 4;

	var bg:FlxSprite;
	var intendedColor:Int;
	private var bgScaleLerp:Float = 0; // Lerp插值进度 (0-1)
	private var bgBeatDuration:Float = 0; // 节拍动画总时长
	private var bgBeatElapsed:Float = 0; // 节拍动画已过去时间

	var missingTextBG:FlxSprite;
	var missingText:FlxText;

	// 转谱进度提示：回车确定游玩后才同步转谱，转谱会阻塞主线程几百 ms 到数秒，
	// 必须先渲染这行提示再开始转谱，避免玩家误以为游戏卡死。
	var convertingText:FlxText;
	private static var convertingPending:Bool = false; // 是否已显示提示、等待下一帧真正开始转谱
	private var pendingSongLower:String = null; // 排队时锁定的曲目参数，避免等待期间滚动导致加载错歌
	private var pendingPoop:String = null;

	var bottomString:String;
	var bottomText:FlxText;
	var bottomBG:FlxSprite;

	var player:MusicPlayer;

	// BPM变化提示相关
	private var bpmText:FlxText;
	private var bpmTextBG:FlxSprite;
	private var _scorePrefix:String = null; // 缓存评分前缀文本，避免每帧 Language.get 分配字符串
	private var lastBPM:Float = -1;
	/** 上一次 BPM 段的目标值（null=非过渡段）。 */
	private var lastBpmRampEnd:Null<Float> = null;
	/** 上一帧是否处于线性过渡进行中。过渡结束靠它每帧检测 true→false，不能等 100ms 轮询（否则卡一下）。 */
	private var lastInRamp:Bool = false;
	/** 过渡结束黄闪的剩余时间（>=0 表示正在黄闪，到 0 后恢复白色）。 */
	private var bpmRampFlashTime:Float = -1;
	private static inline var BPM_FLASH_DURATION:Float = 0.8;
	private var bpmDisplayTime:Float = 0;
	// BPM 检测用累加器替代取模窗口：取模写法（songPosition%250<16）在掉帧/低帧率时
	// 容易错过 16ms 窗口，导致 BPM 变化延迟最多 250ms 才显示。
	private var bpmCheckAccum:Float = 0;

	/** BPM 数值文本：整数不带小数，其余最多一位（四舍五入到 0.1）。普通段用。 */
	private static function formatBpmValue(v:Float):String
	{
		var tenths:Int = Math.round(v * 10);
		if (tenths % 10 == 0) return Std.string(Std.int(tenths / 10));
		return '${Std.int(Math.floor(tenths / 10))}.${tenths % 10}';
	}

	/** 过渡期间的瞬时值：固定一位小数（如 145.0），与"最多一位"的普通显示区分。 */
	private static function formatBpmFixed1(v:Float):String
	{
		var tenths:Int = Math.round(v * 10);
		return '${Std.int(Math.floor(tenths / 10))}.${tenths % 10}';
	}

	/** 取 BPM 段的目标值（非过渡段返回 null）。 */
	private static function getRampEnd(seg:Dynamic):Null<Float>
	{
		return (seg.rampSteps != null && seg.rampSteps > 0 && seg.endBPM != null) ? seg.endBPM : null;
	}

	/**
	 * 刷新 BPM 文本并按需着色（项目已有 applyMarkup 单行多色原理）。
	 * mode: 0=普通（白色）、1=过渡中（瞬时值按趋势上色）、2=过渡到位黄闪。
	 * 用 ASCII "->" 而非 Unicode 箭头，保证 vcr.ttf 能显示。
	 */
	private function refreshBpmText(seg:Dynamic, mode:Int):Void
	{
		var cur:Float = seg.bpm;
		var rampEnd:Null<Float> = getRampEnd(seg);
		var text:String;
		var color:Int = 0xFFFFFFFF;

		if (mode == 1 && rampEnd != null)
		{
			// 过渡中：瞬时值 §标色§，目标值与箭头保持默认白色
			var curStr:String = formatBpmFixed1(cur);
			text = 'BPM: §$curStr§ -> ${formatBpmValue(rampEnd)}';
			color = (rampEnd > cur) ? 0xFFFF5040 : 0xFF40D040; // 涨红跌绿（中国习惯）
		}
		else if (mode == 2)
		{
			// 过渡到位：立即显示最终整数值（不带小数点），颜色由黄渐变回白
			text = 'BPM: §${formatBpmValue(cur)}§';
			color = 0xFFFFD54F;
		}
		else text = 'BPM: ${formatBpmValue(cur)}';

		bpmText.clearFormats();
		bpmText.text = text;
		if (color != 0xFFFFFFFF)
			bpmText.applyMarkup(text, [new FlxTextFormatMarkerPair(new FlxTextFormat(color), '§')]);
		bpmText.x = FlxG.width - bpmText.width - 6;
		bpmText.y = player.progressBarBottomY + 4;
		refreshBpmBackground();
	}

	/**
	 * 黄闪期间每帧把 §标色§ 片段从黄色平滑插值到白色（避免黄→白瞬间硬切）。
	 * 依赖 refreshBpmText(mode=2) 已写入的 §...§ 标记。
	 */
	private function updateBpmFlashColor():Void
	{
		var t:Float = 1 - (bpmRampFlashTime / BPM_FLASH_DURATION); // 0=刚到位(黄) 1=结束(白)
		if (t < 0) t = 0;
		if (t > 1) t = 1;
		// 黄 0xFFFFD54F → 白 0xFFFFFFFF，逐通道线性插值
		var r:Int = Std.int(0xFF + (0xFF - 0xFF) * t);
		var g:Int = Std.int(0xD5 + (0xFF - 0xD5) * t);
		var b:Int = Std.int(0x4F + (0xFF - 0x4F) * t);
		var color:Int = (0xFF << 24) | (r << 16) | (g << 8) | b;
		bpmText.clearFormats();
		bpmText.applyMarkup(bpmText.text, [new FlxTextFormatMarkerPair(new FlxTextFormat(color), '§')]);
	}

	// 回放缓存相关
	private var cachedReplayText:String = "";
	private var cachedReplayIndex:Map<String, Array<String>> = new Map(); // 缓存回放文件索引：歌曲名 -> 难度列表
	private var _replayIndexMod:String = null; // 上次建立索引所用的模组目录，相同则跳过重扫
	// 回放索引按模组目录缓存（静态，会话级）：跨模组滚动时避免反复 readDirectory + Json.parse
	private static var _replayIndexByMod:Map<String, Map<String, Array<String>>> = new Map();
	#if FEATURE_FILESYSTEM
	private var replayButton:FlxButton = null; // 右上角 E 键回放按钮
	#end

	// 谱面信息面板（按 SPACE 预览时显示在右侧）
	private var chartInfoBG:FlxSprite;
	private var chartInfoTitle:FlxText;
	private var chartInfoText:FlxText;
	private var _chartInfoBuilt:Bool = false;
	private var _chartInfoVisible:Bool = true;

	override function create()
	{
		var __t0:Float = haxe.Timer.stamp();
		persistentUpdate = true;
		PlayState.isStoryMode = false;

		// 进入 Freeplay 时临时隐藏 FPS 计数器，避免其遮挡顶部 Tab 栏等 UI；
		// 用全局 forceHideFPS 开关（而不是直接改 fpsVar.visible），
		// 因为窗口缩放等操作会调用 updateFPSCounterVisibility 重新设置可见性。
		Main.forceHideFPS = true;
		Main.updateFPSCounterVisibility();

		// 本状态内所有 HealthIcon 创建都带上 'freeplay' tag，退出时可一次性释放
		HealthIcon._excludeContext = 'freeplay';

		WeekData.reloadWeekFiles(false);
		var __t1:Float = haxe.Timer.stamp();
		trace('[FREEPLAY] reloadWeekFiles: ' + Math.round((__t1 - __t0) * 1000) + 'ms');

		#if DISCORD_ALLOWED
		// Updating Discord Rich Presence
		DiscordClient.changePresence("In the Menus", null);
		#end

		final accept:String = (controls.mobileC) ? "A" : "ACCEPT";
		final reject:String = (controls.mobileC) ? "B" : "BACK";

		if (WeekData.weeksList.length < 1)
		{
			FlxTransitionableState.skipNextTransIn = true;
			persistentUpdate = false;
			MusicBeatState.switchState(new states.ErrorState("NO WEEKS ADDED FOR FREEPLAY\n\nPress " + accept + " to go to the Week Editor Menu.\nPress "
				+ reject + " to return to Main Menu.",
				function() MusicBeatState.switchState(new states.editors.WeekEditorState()),
				function() MusicBeatState.switchState(new states.MainMenuState())));
			return;
		}

		var __addSongCount:Int = 0;
		var __t2:Float = haxe.Timer.stamp();
		for (i in 0...WeekData.weeksList.length)
		{
			if (weekIsLocked(WeekData.weeksList[i]))
				continue;

			var leWeek:WeekData = WeekData.weeksLoaded.get(WeekData.weeksList[i]);
			var leSongs:Array<String> = [];
			var leChars:Array<String> = [];

			for (j in 0...leWeek.songs.length)
			{
				leSongs.push(leWeek.songs[j][0]);
				leChars.push(leWeek.songs[j][1]);
			}

			WeekData.setDirectoryFromWeek(leWeek);
			for (song in leWeek.songs)
			{
				var colors:Array<Int> = song[2];
				if (colors == null || colors.length < 3)
				{
					colors = [146, 113, 253];
				}
				if (song.length > 3 && song[3] != null && Std.isOfType(song[3], String))
				{
					Mods.currentModDirectory = song[3];
				}
				else
				{
					WeekData.setDirectoryFromWeek(leWeek);
				}
				addSong(song[0], i, song[1], FlxColor.fromRGB(colors[0], colors[1], colors[2]));
				__addSongCount++;
			}
		}
		var __t3:Float = haxe.Timer.stamp();
		trace('[FREEPLAY] addSong ×' + __addSongCount + ': ' + Math.round((__t3 - __t2) * 1000) + 'ms');

		var __tModsLoad:Float = haxe.Timer.stamp();
		Mods.loadTopMod();
		trace('[FREEPLAY] Mods.loadTopMod: ' + Math.round((haxe.Timer.stamp() - __tModsLoad) * 1000) + 'ms');

		var __tBg:Float = haxe.Timer.stamp();
		bg = new FlxSprite().loadGraphic(Paths.image('menuDesat'));
		bg.antialiasing = ClientPrefs.data.antialiasing;
		add(bg);
		bg.screenCenter();
		bg.scale.set(1.0, 1.0);
		trace('[FREEPLAY] bg+menuDesat: ' + Math.round((haxe.Timer.stamp() - __tBg) * 1000) + 'ms');

		grpSongs = new FlxTypedGroup<Alphabet>();
		add(grpSongs);

		grpIcons = new FlxTypedGroup<HealthIcon>();
		add(grpIcons);

		// 初始化图标数组和加载状态数组
		iconArray = new Array<HealthIcon>();
		iconLoadStatus = new Array<Bool>();

		// 先按 JSON 配置分组，再只构建当前分区（以及“全部”）的列表
		songs = songsFull;
		buildCategoryList();
		applySavedCategory();
		songs = categorySongs[curCategory];
		var __t4:Float = haxe.Timer.stamp();
		reloadSongList();
		var __t5:Float = haxe.Timer.stamp();
		trace('[FREEPLAY] reloadSongList: ' + Math.round((__t5 - __t4) * 1000) + 'ms');
		WeekData.setDirectoryFromWeek();

		if (curSelected >= songs.length)
			curSelected = 0;
		bg.color = songs[curSelected].color;
		intendedColor = bg.color;
		lerpSelected = curSelected;

		curDifficulty = Math.round(Math.max(0, Difficulty.defaultList.indexOf(lastDifficultyName)));

		scoreText = new FlxText(FlxG.width * 0.7, 5, 0, "", 32);
		scoreText.setFormat(Paths.font(Language.get('game_font2')), 32, FlxColor.WHITE, RIGHT);

		diffText = new FlxText(scoreText.x, scoreText.y + scoreText.height, 0, "", 24);
		diffText.font = scoreText.font;

		modText = new FlxText(scoreText.x, 0, 0, '', 16);
		modText.font = Paths.font("unifont-18.0.01.otf"); // 使用 unifont 以兼容多语言模组名与装饰符号
		var modDir:String = backend.Mods.currentModDirectory;
		var modName:String = (modDir != null && modDir.length > 0) ? modDir : 'Friday Night Funkin\'';
		modText.text = '◆ ' + modName + ' ◆';

		var height:Float = scoreText.y + scoreText.height + 2 + modText.height + 2 + diffText.height + 4;
		scoreBG = new FlxSprite(scoreText.x - 6, 0).makeGraphic(1, Std.int(height), 0xFF000000);
		scoreBG.alpha = 0.6;

		missingTextBG = new FlxSprite().makeGraphic(FlxG.width, FlxG.height, FlxColor.BLACK);
		missingTextBG.alpha = 0.6;
		missingTextBG.visible = false;

		missingText = new FlxText(50, 0, FlxG.width - 100, '', 24);
		missingText.setFormat(Paths.font(Language.get('uitab_font')), 24, FlxColor.WHITE, CENTER, FlxTextBorderStyle.OUTLINE, FlxColor.BLACK);
		missingText.scrollFactor.set();
		missingText.visible = false;

		convertingText = new FlxText(0, FlxG.height / 2 - 30, FlxG.width, '', 32);
		convertingText.setFormat(Paths.font(Language.get('uitab_font')), 32, 0xFFFFD54F, CENTER, FlxTextBorderStyle.OUTLINE, FlxColor.BLACK);
		convertingText.borderSize = 3;
		convertingText.scrollFactor.set();
		convertingText.alignment = CENTER;
		convertingText.text = Language.getWithFallback('freeplay_converting_chart', '正在转谱，请稍候...');
		convertingText.screenCenter(X);
		convertingText.visible = false;

		bottomBG = new FlxSprite(0, FlxG.height - 26).makeGraphic(FlxG.width, 26, 0xFF000000);
		bottomBG.alpha = 0.6;

		final space:String = (controls.mobileC) ? "X" : "SPACE";
		final control:String = (controls.mobileC) ? "C" : "CTRL";
		final reset:String = (controls.mobileC) ? "Y" : "RESET";

		var leText:String = Language.getWithFallback("freeplay_tip",
			"Press {0} to listen to the Song / Press {1} to open the Gameplay Changers Menu / Press {2} to Reset your Score and Accuracy.",
			[space, control, reset]);
		bottomString = leText;
		var size:Int = 16;
		bottomText = new FlxText(bottomBG.x, bottomBG.y + 4, FlxG.width, leText, size);
		// 用按语言映射的像素字体，中文提示才不会显示成空白方块
		bottomText.setFormat(Paths.font(Language.get('uitab_font')), size, FlxColor.WHITE, CENTER);
		bottomText.scrollFactor.set();

		player = new MusicPlayer(this);

		// 创建BPM变化提示背景（先创建，渲染在底层）
		bpmTextBG = new FlxSprite(0, 0); // 初始位置为0,0
		// 预建一张小尺寸纯色底图，之后只通过缩放调整尺寸，
		// 避免每 250ms 用 FlxGraphic.fromRectangle 新建 BitmapData 造成 GC 尖刺。
		bpmTextBG.makeGraphic(8, 8, 0xFF000000);
		bpmTextBG.alpha = 0;
		bpmTextBG.scrollFactor.set(); // 固定位置

		// 创建BPM变化提示文本（后创建，渲染在顶层）
		bpmText = new FlxText(0, 20, 0, "", 32);
		bpmText.setFormat(Paths.font("vcr.ttf"), 32, FlxColor.WHITE, RIGHT);
		bpmText.alpha = 0;
		bpmText.scrollFactor.set(); // 固定位置

		// 缓存评分前缀文本，避免每帧 Language.get 分配字符串
		_scorePrefix = Language.get('score_best_desc');

		// 现在添加所有UI元素到正确的层级（在歌曲和图标之上）
		add(scoreBG);
		add(diffText);
		add(scoreText);
		add(modText);
		add(missingTextBG);
		add(missingText);
		add(convertingText);
		add(bottomBG);
		add(bottomText);
		add(player);
		add(bpmTextBG);
		add(bpmText);

		// 谱面信息面板（右侧居中，预览时显示）
		var infoPanelW:Float = 280;
		var infoPanelH:Float = 200;
		var infoPanelX:Float = FlxG.width - infoPanelW - 12;
		var infoPanelY:Float = (FlxG.height - infoPanelH) / 2;

		chartInfoBG = new FlxSprite(infoPanelX, infoPanelY).makeGraphic(Std.int(infoPanelW), Std.int(infoPanelH), 0xFF000000);
		chartInfoBG.alpha = 0.3;
		chartInfoBG.antialiasing = false;
		chartInfoBG.visible = false;

		// 像素字体（fusion-pixel 12px）：字号用 12 的整数倍并关闭抗锯齿，
		// 否则 18/14 这类非整数倍缩放会让字形被插值，边缘发虚。
		chartInfoTitle = new FlxText(infoPanelX + 8, infoPanelY + 6, infoPanelW - 16, Language.get('chartinfo_title'), 24);
		chartInfoTitle.setFormat(Paths.font(Language.get('uitab_font')), 24, FlxColor.YELLOW, LEFT);
		chartInfoTitle.antialiasing = false;
		chartInfoTitle.visible = false;

		chartInfoText = new FlxText(infoPanelX + 8, infoPanelY + 32, infoPanelW - 16, '', 12);
		chartInfoText.setFormat(Paths.font(Language.get('uitab_font')), 12, FlxColor.WHITE, LEFT);
		chartInfoText.antialiasing = false;
		chartInfoText.visible = false;

		add(chartInfoBG);
		add(chartInfoTitle);
		add(chartInfoText);

		// 顶部分区 Tab 栏 + 搜索框（两者都在这里创建）
		buildHaxeUITopBar();

		changeSelection();
		updateTexts();

		// 预加载回放文件索引（异步，不阻塞主线程）
		preloadReplayIndex();

		addTouchPad('LEFT_FULL', 'A_B_C_X_Y_Z');

		#if FEATURE_FILESYSTEM
		#if !desktop
		// 右上角 E 键回放按钮（仅移动端显示）
		replayButton = new FlxButton(0, 0);
		replayButton.frames = FlxTileFrames.fromFrame(FlxVirtualPad.getFrames().getByName("e"), FlxPoint.get(44 * 3, 127));
		replayButton.resetSizeFromFrame();
		replayButton.solid = false;
		replayButton.immovable = true;
		replayButton.scrollFactor.set();
		replayButton.alpha = 0.8;
		replayButton.color = 0xFF7D00;
		replayButton.antialiasing = true;
		replayButton.scale.set(1.0, 1.0);
		replayButton.setPosition(FlxG.width - replayButton.frameWidth - 60, 60);
		replayButton.onDown.callback = function() loadReplay();
		replayButton.visible = false;
		add(replayButton);
		#end
		#end

		// 桌面端：进入 Freeplay 时显示鼠标（方便点击搜索框等），手柄模式下隐藏
		#if desktop
		FlxG.mouse.visible = !controls.controllerMode;
		#end

		super.create();
	}

	override function closeSubState()
	{
		changeSelection(0, false);
		persistentUpdate = true;
		lastLerpSelected = -9999; // 重置，确保下次更新时重新计算可见范围
		super.closeSubState();
		removeTouchPad();
		addTouchPad('LEFT_FULL', 'A_B_C_X_Y_Z');
	}

	public function addSong(songName:String, weekNum:Int, songCharacter:String, color:Int)
	{
		songsFull.push(new SongMetadata(songName, weekNum, songCharacter, color));
	}

	function weekIsLocked(name:String):Bool
	{
		var leWeek:WeekData = WeekData.weeksLoaded.get(name);
		return (!leWeek.startUnlocked
			&& leWeek.weekBefore.length > 0
			&& (!StoryMenuState.weekCompleted.exists(leWeek.weekBefore) || !StoryMenuState.weekCompleted.get(leWeek.weekBefore)));
	}

	/**
	 * 重建歌曲显示列表（grpSongs / grpIcons / 图标状态数组）。
	 * 在初始创建以及筛选条件变化时调用。
	 *
	 * 不再一次性构建整张列表：只有滚动到可见范围的条目才会被创建（见 updateVisibleItems），
	 * 因此进入耗时与内存占用都不随曲库规模（1000+ 首）增长。
	 */
	private function reloadSongList():Void
	{
		// 重建列表前解除旧图标对纹理的引用，让超出上限的纹理能被回收
		if (iconArray != null)
		{
			for (icon in iconArray)
				untrackIconTexture(icon);
		}
		grpSongs.clear();
		grpIcons.clear();
		iconArray = new Array<HealthIcon>();
		iconLoadStatus = new Array<Bool>();
		songTextArray = new Array<Alphabet>();
		_lastIconVisibles.resize(0); // 列表重建后清空图标可见缓存
		_lastVisibles.resize(0);
		_recycleCursor = 0;
		_listVersion++;

		// 只预填占位：真正的文本/图标在进入可见窗口时按需创建
		for (i in 0...songs.length)
		{
			songTextArray.push(null);
			iconArray.push(null);
			iconLoadStatus.push(false);
		}
	}

	/**
	 * 创建单条菜单文本（Alphabet）。已存在则直接返回。
	 * 创建失败（字体/图集异常）时返回 null，调用方跳过该行。
	 */
	private function ensureSongText(i:Int):Alphabet
	{
		if (i < 0 || i >= songs.length)
			return null;
		var item:Alphabet = songTextArray[i];
		if (item != null)
			return item;

		try
		{
			item = new Alphabet(90, 320, songs[i].songName, true);
		}
		catch (e:Dynamic)
		{
			trace('Failed to create song text for ${songs[i].songName}: ' + e);
			return null;
		}

		item.targetY = i;
		grpSongs.add(item);
		item.scaleX = Math.min(1, 980 / item.width);
		item.snapToPosition();

		// too laggy with a lot of songs, so i had to recode the logic for it
		item.visible = item.active = item.isMenuItem = false;
		songTextArray[i] = item;
		return item;
	}

	/**
	 * 创建单个小图标（HealthIcon）。已存在、或已尝试过（含失败）时返回 null。
	 * 位置由 updateVisibleItems 用投影公式统一设置。
	 */
	private function ensureIcon(i:Int):HealthIcon
	{
		if (i < 0 || i >= songs.length)
			return null;
		if (iconLoadStatus[i])
			return iconArray[i];

		// 先标记已尝试：创建失败也不重试，避免每帧反复探测文件系统
		iconLoadStatus[i] = true;
		var savedDir:String = Mods.currentModDirectory; // 保存当前目录，避免全局目录被污染
		Mods.currentModDirectory = songs[i].folder;
		var ic:HealthIcon = null;
		try
		{
			ic = new HealthIcon(songs[i].songCharacter);
		}
		catch (e:Dynamic)
		{
			trace('Failed to create icon for ${songs[i].songName}: ' + e);
		}
		Mods.currentModDirectory = savedDir; // 无论成败都恢复选中曲目的目录
		if (ic == null)
			return null;

		ic.sprTracker = null; // 位置在 updateVisibleItems 里用投影公式手动设置
		ic.visible = ic.active = false;
		iconArray[i] = ic;
		grpIcons.add(ic);
		trackIconTexture(ic);
		return ic;
	}

	// 登记一个图标对纹理的引用：同一张图标（同一角色）被多首曲子共用时只记录次数。
	private function trackIconTexture(icon:HealthIcon):Void
	{
		if (icon == null || icon.graphic == null || icon.graphic.key == null) return;
		var key:String = icon.graphic.key;
		_iconTexRefs.set(key, (_iconTexRefs.exists(key) ? _iconTexRefs.get(key) : 0) + 1);

		var idx:Int = _iconTexLRU.indexOf(key);
		if (idx >= 0) _iconTexLRU.splice(idx, 1);
		_iconTexLRU.push(key);
		trimIconTextures();
	}

	// 图标被回收/重建时解除引用，引用归零后纹理才允许被释放。
	private function untrackIconTexture(icon:HealthIcon):Void
	{
		if (icon == null || icon.graphic == null || icon.graphic.key == null) return;
		var key:String = icon.graphic.key;
		var n:Int = _iconTexRefs.exists(key) ? _iconTexRefs.get(key) : 0;
		if (n <= 1) _iconTexRefs.remove(key);
		else _iconTexRefs.set(key, n - 1);
		trimIconTextures();
	}

	// 超出上限时从最久未使用的纹理开始销毁；仍被其它图标引用的跳过，不阻断后面可回收的条目。
	private function trimIconTextures():Void
	{
		var i:Int = 0;
		var released:Int = 0;
		while (_iconTexLRU.length > ICON_TEXTURE_CAP && i < _iconTexLRU.length && released < ICON_RELEASE_PER_TRIM)
		{
			var key:String = _iconTexLRU[i];
			if (_iconTexRefs.exists(key) && _iconTexRefs.get(key) > 0)
			{
				i++;
				continue;
			}
			_iconTexLRU.splice(i, 1);
			_iconTexRefs.remove(key);
			Paths.releaseGraphic(key);
			released++;
		}
	}

	/**
	 * 远距离回收：把离选中项太远的条目从组里移除并置空，交给 GC 释放。
	 * 每帧只处理少量索引，完整扫描一圈的开销可以忽略；内存因此不随浏览时长增长。
	 */
	private function recycleDistantItems():Void
	{
		var n:Int = songs.length;
		if (n == 0)
			return;

		for (_ in 0...Std.int(Math.min(RECYCLE_PER_FRAME, n)))
		{
			if (_recycleCursor >= n)
				_recycleCursor = 0;
			var i:Int = _recycleCursor++;
			var distance:Int = (i > curSelected) ? (i - curSelected) : (curSelected - i);

			var item:Alphabet = songTextArray[i];
			if (distance > RECYCLE_DISTANCE && item != null && !item.visible)
			{
				grpSongs.remove(item, true);
				songTextArray[i] = null;
			}

			// 图标比文本更早回收：图标纹理是常驻显存/内存的大头，
			// 只保留窗口附近的一小段（±ICON_RECYCLE_DISTANCE），让纹理总量有上限。
			var icon:HealthIcon = iconArray[i];
			if (distance > ICON_RECYCLE_DISTANCE && icon != null && !icon.visible)
			{
				grpIcons.remove(icon, true);
				iconArray[i] = null;
				iconLoadStatus[i] = false; // 滚回来时允许重新创建
				untrackIconTexture(icon); // 解除纹理引用，超出上限的部分会被真正释放
			}
		}
	}

	/**
	 * 根据搜索框内容筛选曲目。
	 * @param filterStr 搜索关键字（大小写不敏感，支持空格）
	 */
	private function applyFilter(filterStr:String):Void
	{
		// 按空格分词，每个非空词都需出现在曲名中（多词 AND 搜索）。
		// 这样单独输入空格（或首尾空格）不会让列表变空，也自然支持带空格的曲名。
		var f:String = filterStr.toLowerCase().trim();
		var tokens:Array<String> = f.split(" ");

		// 始终在当前分区内筛选（"全部"分区对应的列表本身就是完整曲库），
		// 避免选中自定义分区后一输入关键字就变成跨分区（全部）的结果。
		var hasQuery:Bool = !(tokens.length == 1 && tokens[0].length == 0);
		var baseList:Array<SongMetadata> = (curCategory >= 0 && curCategory < categorySongs.length) ? categorySongs[curCategory] : songsFull;

		if (!hasQuery)
		{
			songs = baseList;
		}
		else
		{
			songs = baseList.filter(function(s:SongMetadata):Bool
			{
				var name:String = s.songName.toLowerCase();
				for (token in tokens)
				{
					if (token.length > 0 && name.indexOf(token) == -1)
						return false;
				}
				return true;
			});
		}

		// 先钳位选中项再重建列表，让分帧构建的"可见窗口"围绕正确位置同步补建
		if (curSelected >= songs.length)
			curSelected = 0;
		lerpSelected = curSelected;

		reloadSongList();

		if (songs.length > 0)
		{
			changeSelection();
		}
		else
		{
			intendedScore = 0;
			intendedRating = 0;
			scoreText.text = '';
			diffText.text = '';
		}
	}

	// ==================== 分区与 Tab 栏 ====================

	/**
	 * 读取 freeplay_categories.json（模组自带 + 全局），把歌曲分进各个分区。
	 * 顺序：索引 0 恒为“全部”，之后紧跟“未分类”（若有），
	 * 最后是 JSON 中定义的、且至少有一首歌的自定义分区。
	 * （固定分区放 UI 第一行，自定义分区放第二行）
	 * 同一首歌可以出现在多个分区（各分区列表独立去重）。
	 */
	private function buildCategoryList():Void
	{
		categoryList = [];
		categorySongs = [];

		var allCat:FreeplayCategory = new FreeplayCategory();
		allCat.id = CATEGORY_ALL_ID;
		allCat.name = OptionsLanguage.get('freeplay_category_all', 'ALL');
		categoryList.push(allCat);
		categorySongs.push(songsFull);

		// 每首歌的曲名路径 / 归一化文件夹 / 周目名只算一次：
		// 1000+ 首 × 多个分区时不再重复分配字符串，也不再对数组反复 indexOf（原来整体是 O(n²)）
		var n:Int = songsFull.length;
		var songPaths:Array<String> = [];
		var songFolders:Array<String> = [];
		var songWeekFiles:Array<String> = [];
		var songWeekNames:Array<String> = [];
		for (i in 0...n)
		{
			var meta:SongMetadata = songsFull[i];
			songPaths.push(Paths.formatToSongPath(meta.songName));
			songFolders.push(FreeplayCategory.normalizeFolderName(meta.folder));
			songWeekFiles.push(getWeekFileName(meta));
			songWeekNames.push(getWeekDisplayName(meta));
		}

		// 先解析自定义分区（不直接入列表，等“未分类”插队到前面后再合并）
		var customCats:Array<FreeplayCategory> = [];
		var customSongs:Array<Array<SongMetadata>> = [];
		var configured:Array<FreeplayCategory> = FreeplayCategory.loadAll();
		var anyMatched:Array<Bool> = [];
		for (i in 0...n)
			anyMatched.push(false);

		for (cat in configured)
		{
			var list:Array<SongMetadata> = [];
			var member:Array<Bool> = [];
			for (i in 0...n)
				member.push(false);

			// 先按 JSON 里 songs 的书写顺序放入：逐条按 [曲名, 文件夹] 精确匹配，
			// 这样分区内的曲目顺序与配置一致，而不是沿用全局列表顺序。
			// exclude 优先：被显式排除的曲目即便写在 songs 里也不放入（编辑器用它来移出规则命中的歌）。
			for (s in cat.songs)
			{
				var songPath:String = s[0];
				var folderFilter:String = (s[1] == null) ? '' : s[1];
				var folderNorm:String = (folderFilter.length == 0) ? '' : FreeplayCategory.normalizeFolderName(folderFilter);
				for (i in 0...n)
				{
					if (member[i])
						continue;
					if (songPaths[i] != songPath)
						continue;
					if (folderFilter.length > 0 && folderNorm != songFolders[i])
						continue;
					if (cat.isExcludedPrepared(songPath, songFolders[i]))
						continue;
					member[i] = true;
					anyMatched[i] = true;
					list.push(songsFull[i]);
					break; // 一条配置只取第一个匹配（同名曲目可能存在于多个模组）
				}
			}

			// 再按 folders / weeks 补齐 songs 里没写到的曲目（没有这些规则时不会有多余项）
			for (i in 0...n)
			{
				if (member[i])
					continue;
				if (cat.matchesRulesPrepared(songFolders[i], songWeekFiles[i], songWeekNames[i]))
				{
					member[i] = true;
					anyMatched[i] = true;
					list.push(songsFull[i]);
				}
			}

			if (list.length == 0)
				continue; // 空分区不显示，避免点了却看不到歌
			customCats.push(cat);
			customSongs.push(list);
		}

		// 未分类：没被任何自定义分区匹配到的歌（紧跟“全部”，固定在第一行）
		var uncategorized:Array<SongMetadata> = [];
		for (i in 0...n)
		{
			if (!anyMatched[i])
				uncategorized.push(songsFull[i]);
		}
		if (uncategorized.length > 0)
		{
			var unc:FreeplayCategory = new FreeplayCategory();
			unc.id = CATEGORY_UNCAT_ID;
			unc.name = OptionsLanguage.get('freeplay_category_uncategorized', '未分类');
			categoryList.push(unc);
			categorySongs.push(uncategorized);
		}

		for (i in 0...customCats.length)
		{
			categoryList.push(customCats[i]);
			categorySongs.push(customSongs[i]);
		}

		if (curCategory >= categoryList.length)
			curCategory = 0;
	}

	/** 曲目所属周目的文件名（WeekData.weeksList 里的值）。 */
	private function getWeekFileName(meta:SongMetadata):String
	{
		if (meta.week >= 0 && meta.week < WeekData.weeksList.length)
			return WeekData.weeksList[meta.week];
		return '';
	}

	/** 曲目所属周目的显示名（week JSON 的 weekName）。 */
	private function getWeekDisplayName(meta:SongMetadata):String
	{
		var key:String = getWeekFileName(meta);
		if (key.length == 0)
			return '';
		var week:WeekData = WeekData.weeksLoaded.get(key);
		return (week != null && week.weekName != null) ? week.weekName : '';
	}

	/** 恢复上次停留的分区（ClientPrefs.data.freeplayCategory）。 */
	private function applySavedCategory():Void
	{
		curCategory = 0;
		var saved:String = ClientPrefs.data.freeplayCategory;
		if (saved == null || saved.length == 0)
			return;
		for (i in 0...categoryList.length)
		{
			if (categoryList[i].id == saved)
			{
				curCategory = i;
				return;
			}
		}
	}

	/**
	 * 切换分区并重建列表。
	 * @param delta 相对位移（±1 用于 Q/E、肩键）
	 * @param index 直接指定分区索引（点击 Tab 时）
	 */
	private function switchCategory(delta:Int = 0, index:Int = -1, playSound:Bool = true):Void
	{
		if (categoryList.length <= 1 || songsFull.length == 0)
			return;
		if (player != null && player.playingMusic)
			return; // 试听中不切区，避免音频与列表状态不同步

		var target:Int = (index >= 0) ? index : FlxMath.wrap(curCategory + delta, 0, categoryList.length - 1);
		if (target < 0 || target >= categoryList.length || target == curCategory)
			return;

		curCategory = target;
		ClientPrefs.data.freeplayCategory = categoryList[curCategory].id;
		// 延迟写档：切区时只改内存，真正落盘放到离开 Freeplay 时，避免连续按 Q/E 反复写存档
		categoryPrefsDirty = true;

		curSelected = 0;
		lerpSelected = 0;
		lastLerpSelected = -9999;
		listFade = 0; // 列表淡入

		if (playSound)
			FlxG.sound.play(Paths.sound('scrollMenu'), 0.4);

		applyFilter(getSearchText());
		syncTabSelection();
	}

	/** 固定分区数量：索引 0 恒为“全部”，若有“未分类”则再占一位。 */
	private function fixedTabCount():Int
	{
		return (categoryList.length >= 2 && categoryList[1].id == CATEGORY_UNCAT_ID) ? 2 : 1;
	}

	/** 把选中态同步到两行 Tab（两行互斥，当前分区不在某行时该行取消选中）。 */
	private function syncTabSelection():Void
	{
		var fixedCount:Int = fixedTabCount();
		if (fixedTabBar != null)
		{
			if (curCategory < fixedCount)
				fixedTabBar.setSelected(curCategory);
			else
				fixedTabBar.clearSelection();
		}
		if (customTabBar != null)
		{
			if (curCategory >= fixedCount)
				customTabBar.setSelected(curCategory - fixedCount);
			else
				customTabBar.clearSelection();
		}
	}

	// ==================== HaxeUI 焦点清理（防退出崩溃 / 防自动聚焦） ====================

	private static var _focusCleanupHooked:Bool = false;

	/** 在游戏启动时调用一次（必须早于 HaxeUI Toolkit 首次初始化注册，见 clearHaxeUIFocus）。 */
	public static function initHaxeUIFocusCleanup():Void
	{
		if (_focusCleanupHooked)
			return;
		_focusCleanupHooked = true;
		FlxG.signals.preStateSwitch.add(clearHaxeUIFocus);
	}

	/**
	 * 切换 state 前清空 HaxeUI 焦点记录：
	 * FocusManager.removeView 在移除根组件时会按 _lastFocuses 重新聚焦（可能聚焦搜索框），
	 * 触发 FlxInputText.startFocus → getScreenBounds 在 state 销毁阶段访问失效对象而崩溃。
	 * 这里抢在 HaxeUI ScreenImpl 的 preStateSwitch 监听之前失焦并清空记录，绕开该路径。
	 */
	private static function clearHaxeUIFocus():Void
	{
		if (!Toolkit.initialized)
			return;
		var fm:haxe.ui.focus.FocusManager = haxe.ui.focus.FocusManager.instance;
		@:privateAccess
		{
			// focus=false 会触发 FocusManager.set_focus（内部读写 _lastFocuses），
			// 先复制到数组再遍历，避免边遍历边修改 Map
			var items:Array<haxe.ui.focus.IFocusable> = [];
			for (item in fm._lastFocuses)
				items.push(item);
			for (item in items)
			{
				if (item != null)
					item.focus = false;
			}
			fm._lastFocuses.clear();
		}
	}

	/** 创建顶部分区 Tab 栏（Flixel 自绘）与搜索框（HaxeUI），只在进入 Freeplay 时调用一次。 */
	private function buildHaxeUITopBar():Void
	{
		// 首次使用时初始化 HaxeUI Toolkit（幂等）；禁用 DPI 自动缩放，保证坐标与 Flixel 屏幕坐标一致
		if (!Toolkit.initialized)
		{
			Toolkit.autoScale = false;
			Toolkit.init();
		}
		// FocusManager 默认会在组件加入屏幕时自动聚焦第一个可聚焦组件，
		// 导致进入 Freeplay 后搜索框意外持有焦点、方向键/滚轮被输入判定吞掉；全局关闭。
		haxe.ui.focus.FocusManager.instance.autoFocus = false;
		applyHaxeThemeOverrides();

		var font:String = Paths.font('unifont-18.0.01.otf');
		// 曲目数角标用 fusion-pixel 像素字体（uitab_font 按语言映射到 zh_hans / zh_hant / latin）
		var badgeFont:String = Paths.font(Language.get('uitab_font'));

		var fixedCount:Int = fixedTabCount();

		// ---- 第一行：固定分区（全部 / 未分类）----
		fixedTabBar = new FreeplayTabBar(font, badgeFont);
		fixedTabBar.rowY = TAB_ROW_Y;
		var fixedTitles:Array<String> = [];
		var fixedCounts:Array<Int> = [];
		var fixedColors:Array<Int> = [];
		for (i in 0...fixedCount)
		{
			fixedTitles.push(categoryList[i].getDisplayName());
			fixedCounts.push(categorySongs[i].length);
			fixedColors.push(categoryList[i].color);
		}
		fixedTabBar.build(fixedTitles, fixedCounts, curCategory, fixedColors);
		fixedTabBar.onSelect = function(idx:Int)
		{
			if (haxeSearchField != null)
				haxeSearchField.focus = false;
			switchCategory(0, idx);
		};
		fixedTabBar.addTo(this);
		fixedTabBar.setVisible(true);

		// ---- 第二行：自定义分区（索引从 fixedCount 开始）----
		customTabBar = new FreeplayTabBar(font, badgeFont);
		customTabBar.rowY = CUSTOM_ROW_Y;
		var customTitles:Array<String> = [];
		var customCounts:Array<Int> = [];
		var customColors:Array<Int> = [];
		for (i in fixedCount...categoryList.length)
		{
			customTitles.push(categoryList[i].getDisplayName());
			customCounts.push(categorySongs[i].length);
			customColors.push(categoryList[i].color);
		}
		customTabBar.build(customTitles, customCounts, curCategory - fixedCount, customColors);
		customTabBar.onSelect = function(idx:Int)
		{
			if (haxeSearchField != null)
				haxeSearchField.focus = false;
			switchCategory(0, fixedCount + idx);
		};
		customTabBar.addTo(this);
		customTabBar.setVisible(customTitles.length > 0);

		// ---- 曲目筛选框（第一行，紧跟未分类右侧；位置在 layoutTopBar 里算）----
		haxeSearchBox = new HBox();
		haxeSearchBox.height = SEARCH_BOX_H;
		haxeSearchBox.styleString = 'padding: 0; horizontal-spacing: 8px; vertical-align: center;';

		var searchLabel:Label = new Label();
		searchLabel.text = OptionsLanguage.get('freeplay_songfilter', 'SONGFILTER:');
		searchLabel.styleString = 'font-name: $font; font-size: ${TOP_FONT_SIZE}px; color: #FFFFFF;';
		haxeSearchBox.addComponent(searchLabel);

		haxeSearchField = new TextField();
		haxeSearchField.text = '';
		haxeSearchField.maxChars = 32;
		haxeSearchField.percentWidth = 100;
		haxeSearchField.height = 24;
		// 背景/边框由 applyHaxeThemeOverrides 的 .textfield 规则统一处理，这里只设字体与内边距
		haxeSearchField.styleString = 'font-name: $font; font-size: ${TOP_FONT_SIZE}px; padding: 3px 6px;';
		haxeSearchField.registerEvent(UIEvent.CHANGE, function(_) {
			if (_suppressSearchChange)
				return;
			var txt:String = getSearchText();
			// 去除可能由 TAB 误输入的制表符，避免筛选异常
			if (txt.indexOf('\t') >= 0)
			{
				haxeSearchField.text = txt.split('\t').join('');
				return;
			}
			applyFilter(txt);
		});
		// 回车提交后取消聚焦，避免继续拦截选歌/方向键
		haxeSearchField.registerEvent(UIEvent.SUBMIT, function(_) haxeSearchField.focus = false);
		haxeSearchBox.addComponent(haxeSearchField);

		// ---- 分区编辑入口（触屏没有 Tab 键，放一个按钮在第一行末尾）----
		// 用 Flixel 自绘的斜切卡片按钮：和分区 Tab 卡片同一套视觉，斜角方向相反，
		// 文字固定 #87CEEB。HaxeUI 的 Button 套不出这种卡片风格。
		// 不要放进 haxeSearchBox（TextField 用 percentWidth=100，会把它挤出可视区），
		// 直接挂到 state 上，位置由 layoutTopBar 计算。
		categoryEditButton = new FreeplaySkewButton(font, OptionsLanguage.get('freeplay_cat_editor_entry', 'EDIT'));
		categoryEditButton.onClick = function() {
			if (haxeSearchField != null)
				haxeSearchField.focus = false;
			openCategoryEditor();
		};
		categoryEditButton.addTo(this);

		Screen.instance.addComponent(haxeSearchBox);

		syncTabSelection();
		// 强制做一次布局（此时高分文本还没生成，先按满宽摆放，changeDiff 后会被精确重排）
		layoutTopBar();
	}

	/**
	 * 顶部三块的摆放：第一行固定分区 + 曲目筛选框，第二行自定义分区。
	 * 两行都避让右上角的高分面板，第二行的宽度完全跟着面板左边界走。
	 */
	private function layoutTopBar():Void
	{
		if (fixedTabBar == null || haxeSearchBox == null)
			return;

		var panelLeft:Float = (highscoreLeft > 0) ? highscoreLeft : FlxG.width;
		if (topBarWidth == FlxG.width && Math.abs(panelLeft - lastLayoutPanelLeft) < 1)
			return;
		topBarWidth = FlxG.width;
		lastLayoutPanelLeft = panelLeft;

		// 第一行固定分区按内容自然宽度摆放，筛选框紧接其右侧
		var fixedW:Float = Math.min(fixedTabBar.getContentWidth(), Math.max(180, FlxG.width * 0.45));
		fixedTabBar.layout(TOP_BAR_X, fixedW);

		// 分区编辑按钮占最右侧（宽度按文字长度算，与卡片同高），筛选框宽度要把它扣掉，避免被挤出面板
		var editW:Float = (categoryEditButton != null) ? categoryEditButton.width : EDIT_BTN_W;
		var searchX:Float = TOP_BAR_X + fixedW + SEARCH_GAP;
		var searchW:Float = panelLeft - PANEL_GAP - searchX - editW - SEARCH_GAP;
		if (searchW < 100)
			searchW = 100;
		haxeSearchBox.x = searchX;
		haxeSearchBox.y = SEARCH_ROW_Y;
		haxeSearchBox.width = searchW;
		haxeSearchBox.height = SEARCH_BOX_H;

		if (categoryEditButton != null)
			// 与第一行分区卡片同高同基线，斜角方向相反
			categoryEditButton.layout(searchX + searchW + SEARCH_GAP, TAB_ROW_Y);

		// 第二行：显示范围跟着高分面板的长度收缩
		customTabBar.layout(TOP_BAR_X, Math.max(160, panelLeft - PANEL_GAP - TOP_BAR_X));
	}

	/**
	 * 覆盖 HaxeUI 默认主题里 TextField 的浅色网页风样式
	 * （圆角、渐变、hover 变浅、按下内阴影、底部边框线）。
	 * 通过 Toolkit.styleSheet 注入全局规则：主题规则先加载，注入规则后 merge，同选择器属性覆盖生效。
	 * parse 内部按内容 hash 去重，多次进入 Freeplay 不会重复注入。
	 * 字体不走这里：带空格/反斜杠的字体路径在 CSS 值解析里有风险，改由组件 styleString 单独设置。
	 */
	private function applyHaxeThemeOverrides():Void
	{
		Toolkit.styleSheet.parse('
			.textfield {
				border-radius: 0px;
				filter: none;
				background-color: #000000;
				background-color-end: #000000;
				background-opacity: 0.5;
				border-size: 1px;
				border-color: #666666;
				color: #FFFFFF;
			}
			.textfield:active {
				border-size: 1px;
				border-color: #FFD800;
				filter: none;
			}
		');
	}

	/** 搜索框当前内容。 */
	private function getSearchText():String
	{
		if (haxeSearchField == null)
			return '';
		var txt:String = haxeSearchField.text;
		return (txt == null) ? '' : txt;
	}

	/** 是否正在搜索框内输入（避免空格/方向键等被 freeplay 逻辑拦截）。 */
	private function isTypingSearch():Bool
	{
		return haxeSearchField != null && haxeSearchField.focus;
	}

	/** 显示/隐藏顶部两行 Tab 栏与筛选框（试听预览时整条隐藏）。 */
	private function setHaxeTopBarVisible(visible:Bool):Void
	{
		if (haxeSearchBox != null)
			haxeSearchBox.hidden = !visible;
		if (fixedTabBar != null)
			fixedTabBar.setVisible(visible);
		if (customTabBar != null)
			customTabBar.setVisible(visible && categoryList.length > fixedTabCount());
		if (!visible && haxeSearchField != null)
			haxeSearchField.focus = false;
		if (categoryEditButton != null)
			categoryEditButton.setVisible(visible);
	}

	// ==================== 分区编辑器 ====================

	/** 打开分区编辑器（非试听播放时）。 */
	private function openCategoryEditor():Void
	{
		if (categoryEditor != null || player == null || player.playingMusic)
			return;
		if (Controls.instance.isInSubstate)
			return;

		if (haxeSearchField != null)
			haxeSearchField.focus = false;
		setHaxeTopBarVisible(false);
		// 编辑器是整屏覆盖层：先隐藏虚拟按键，避免底部触控按钮盖住列表抢走触摸。
		// 这里只隐藏不销毁——openCategoryEditor 可能在 update() 中途被 TAB 键触发，
		// 销毁会让同一帧后续代码访问 touchPad 时崩溃（Null Object Reference）。
		if (touchPad != null)
		{
			touchPad.visible = false;
			touchPad.active = false;
		}

		#if desktop
		FlxG.mouse.visible = true;
		#end

		// 新建的分区 id 依赖 songsFull 里的曲目信息，编辑器内部自行读取并保存
		categoryEditor = new FreeplayCategoryEditor(songsFull);
		categoryEditor.onClose = closeCategoryEditor;
		categoryEditor.onSaved = onCategoryEditorSaved;
		categoryEditor.build();
		FlxG.sound.play(Paths.sound('scrollMenu'), 0.4);
	}

	/** 关闭编辑器（不写盘），并恢复顶部 Tab 栏。 */
	private function closeCategoryEditor():Void
	{
		if (categoryEditor == null)
			return;
		categoryEditor.destroy();
		categoryEditor = null;
		// 恢复被隐藏的虚拟按键
		if (touchPad != null)
		{
			touchPad.visible = true;
			touchPad.active = true;
		}
		if (!player.playingMusic)
			setHaxeTopBarVisible(true);
	}

	/** 编辑器保存成功：先关掉界面，再按新配置重建分区与 Tab 栏。 */
	private function onCategoryEditorSaved():Void
	{
		closeCategoryEditor();
		rebuildAfterCategoryEdit();
		FlxG.sound.play(Paths.sound('scrollMenu'), 0.4);
	}

	/**
	 * 分区配置变更后重建：分区列表、顶部两行 Tab、搜索框与左侧曲目列表。
	 * 尽量保持当前停留的分区（按 id 找回，找不到则回到“全部”）。
	 */
	private function rebuildAfterCategoryEdit():Void
	{
		var searchText:String = getSearchText();
		var curId:String = (curCategory >= 0 && curCategory < categoryList.length) ? categoryList[curCategory].id : '';

		buildCategoryList();
		curCategory = 0;
		for (i in 0...categoryList.length)
		{
			if (categoryList[i].id == curId)
			{
				curCategory = i;
				break;
			}
		}

		destroyHaxeUITopBar();
		buildHaxeUITopBar();

		if (haxeSearchField != null)
		{
			_suppressSearchChange = true;
			haxeSearchField.text = searchText;
			_suppressSearchChange = false;
		}
		applyFilter(searchText);
	}

	/** 释放顶部两行 Tab 栏与搜索框（重建前调用；HaxeUI 组件需要显式移除）。 */
	private function destroyHaxeUITopBar():Void
	{
		if (fixedTabBar != null)
		{
			fixedTabBar.destroy();
			fixedTabBar = null;
		}
		if (customTabBar != null)
		{
			customTabBar.destroy();
			customTabBar = null;
		}
		if (haxeSearchBox != null)
		{
			if (haxeSearchField != null)
				haxeSearchField.focus = false;
			Screen.instance.removeComponent(haxeSearchBox);
			haxeSearchBox = null;
			haxeSearchField = null;
		}
		if (categoryEditButton != null)
		{
			categoryEditButton.destroy();
			categoryEditButton = null;
		}
		// 强制下次 layoutTopBar 重新摆放
		topBarWidth = 0;
		lastLayoutPanelLeft = -1000;
	}

	/** 每帧维护：窗口尺寸变化后重新摆放（高分面板宽度变化由 positionHighscore 触发）。 */
	private function updateHaxeTopBar():Void
	{
		if (haxeSearchBox == null)
			return;
		if (topBarWidth == FlxG.width)
			return;
		layoutTopBar();
	}

	/** 鼠标是否悬停在任意一行 Tab 栏上（用于屏蔽歌曲列表的滚轮）。 */
	private function isMouseOverTabBar():Bool
	{
		return (fixedTabBar != null && fixedTabBar.isOverBar()) || (customTabBar != null && customTabBar.isOverBar());
	}

	/** 鼠标/触摸点是否落在顶部区域（搜索框或 Tab 栏）。 */
	private function isMouseOverTopBar():Bool
	{
		if (haxeSearchBox != null && !haxeSearchBox.hidden)
		{
			var mx:Float = FlxG.mouse.x;
			var my:Float = FlxG.mouse.y;
			if (mx >= haxeSearchBox.x && mx <= haxeSearchBox.x + haxeSearchBox.width && my >= haxeSearchBox.y
				&& my <= haxeSearchBox.y + haxeSearchBox.height)
				return true;
		}
		return isMouseOverTabBar();
	}

	var instPlaying:Int = -1;

	// 媒体卡片控制：命令驱动的自动试听标志（下一曲/上一曲/播放）
	var mediaAutoPlay:Bool = false;
	var mediaStateTick:Float = 0;
	#if android
	// 原生试听后端是否激活（设置开关 + 本次试听走 Java）
	var nativePreviewActive:Bool = false;
	// 本地插值时钟：Java 状态刷新间隔 100ms，用本地时间推进保持 BPM/进度平滑
	var nativePosEstimate:Float = 0;
	var nativePosStamp:Float = 0;
	var nativePlayingEstimate:Bool = false;
	#end

	public static var vocals:FlxSound = null;
	public static var opponentVocals:FlxSound = null;

	var holdTime:Float = 0;

	var stopMusicPlay:Bool = false;
	var lastTypingTick:Int = -99999; // 上次处于搜索输入状态的帧时间

	override function update(elapsed:Float)
	{
		// 帧级创建预算归零：保证 updateVisibleItems 无论本帧被调用几次，总量受同一预算约束
		_frameTextCreated = 0;
		_frameIconCreated = 0;

		if (WeekData.weeksList.length < 1)
			return;

		// 分区编辑器打开时接管全部输入：只处理退出键，其余交给 HaxeUI 组件
		if (categoryEditor != null)
		{
			// 退出只认 ESC 键（或编辑器里的「取消」按钮）：BACK 默认还绑着 BACKSPACE，
			// 用它判断会导致打字时一按退格就退出编辑器
			if (FlxG.keys.justPressed.ESCAPE)
			{
				// 保存目标弹窗 / 系统软键盘展开时，ESC 只关最上层，不关整个编辑器
				if (categoryEditor.cancelTargetPicker() || categoryEditor.cancelSoftKeyboard())
				{
					FlxG.sound.play(Paths.sound('cancelMenu'));
					super.update(elapsed);
					return;
				}
				// 输入框聚焦时 ESC 只取消聚焦（再按一次 ESC 才真正退出）
				if (categoryEditor.isTyping())
				{
					categoryEditor.blurFields();
					super.update(elapsed);
					return;
				}
				closeCategoryEditor();
				FlxG.sound.play(Paths.sound('cancelMenu'));
				super.update(elapsed);
				return;
			}
			// 每帧驱动虚拟列表：同步勾选状态 + 按滚动位置重绑可见行
			categoryEditor.update();
			super.update(elapsed);
			return;
		}

		// 是否正在搜索框中输入（避免空格/方向键等被 freeplay 逻辑拦截）
		var typingSearch:Bool = isTypingSearch();
		if (typingSearch)
		{
			lastTypingTick = FlxG.game.ticks;
			// 点击/触摸顶栏以外的区域立刻取消搜索框焦点，避免焦点被困住、只能靠 ESC 脱身
			if (FlxG.mouse.justPressed && !isMouseOverTopBar())
			{
				haxeSearchField.focus = false;
				typingSearch = false;
			}
		}

		// 窗口尺寸变化后重新摆放搜索框与 Tab 栏
		updateHaxeTopBar();
		// 分区 Tab：悬停/点击/横向拖动/滚轮全部由 FreeplayTabBar 内部处理（两行各自独立）
		if (!Controls.instance.isInSubstate)
		{
			if (fixedTabBar != null)
				fixedTabBar.update(elapsed);
			if (customTabBar != null)
				customTabBar.update(elapsed);
			if (categoryEditButton != null)
				categoryEditButton.update(elapsed);
		}
		if (listFade < 1)
			listFade = Math.min(1, listFade + elapsed * 5);

		// 键盘 Q/E 与手柄肩键切分区（左右方向键仍保留给选歌）
		if (!typingSearch && !player.playingMusic && !Controls.instance.isInSubstate && songsFull.length > 0 && categoryList.length > 1)
		{
			if (FlxG.keys.justPressed.Q)
				switchCategory(-1);
			else if (FlxG.keys.justPressed.E)
				switchCategory(1);

			if (FlxG.gamepads.anyJustPressed(FlxGamepadInputID.LEFT_SHOULDER))
				switchCategory(-1);
			else if (FlxG.gamepads.anyJustPressed(FlxGamepadInputID.RIGHT_SHOULDER))
				switchCategory(1);
		}

		// 桌面端：非手柄模式时保持鼠标可见（含试听播放期间，播放器有可点击按钮）
		#if desktop
		if (!controls.controllerMode && !FlxG.mouse.visible)
			FlxG.mouse.visible = true;
		#end

		// 未在播放预览时恢复搜索框与模组名文本显示（播放预览时由 SPACE 分支隐藏）
		if (!player.playingMusic && haxeSearchBox != null && haxeSearchBox.hidden)
			setHaxeTopBarVisible(true);
		if (!player.playingMusic && !modText.visible)
			modText.visible = true;

		// 谱面信息面板：仅在预览播放时显示，可通过 TAB 手动切换
		if (_chartInfoBuilt)
		{
			var showInfo:Bool = player.playingMusic && _chartInfoVisible;
			chartInfoBG.visible = showInfo;
			chartInfoTitle.visible = showInfo;
			chartInfoText.visible = showInfo;
		}

		// TAB：试听播放时切换谱面信息面板，非播放时打开分区编辑器
		if (FlxG.keys.justPressed.TAB && !typingSearch && !Controls.instance.isInSubstate)
		{
			if (player.playingMusic)
				_chartInfoVisible = !_chartInfoVisible;
			else
				openCategoryEditor();
		}

		// 后台预解析当前选中曲目的谱面，让按下确认键时直接命中缓存
		updateChartPrefetch(elapsed);

		if (FlxG.sound.music.volume < 0.7)
			FlxG.sound.music.volume += 0.5 * elapsed;

		// ---- 媒体卡片：写状态 + 消费控制命令（仅 Android，其他平台控制器为空实现）----
		updateMediaCard(elapsed);

		// 更新Conductor.songPosition以触发beatHit
		if (player.playingMusic && FlxG.sound.music != null)
		{
			#if android
			// 原生后端：用插值后的 Java 进度；否则用 Haxe 音频时间
			var posSource:Float = nativePreviewActive ? nativePosEstimate : FlxG.sound.music.time;
			Conductor.songPosition = posSource + ClientPrefs.data.noteOffset;
			#else
			Conductor.songPosition = FlxG.sound.music.time + ClientPrefs.data.noteOffset;
			#end

			// 每帧轻量检测是否处于线性过渡（不复制 struct、不算 exp）。
			// 过渡结束的 true→false 翻转必须每帧捕捉——若塞进 100ms 轮询里会卡一下才显示到位值。
			var inRamp:Bool = Conductor.isInBpmRamp(Conductor.songPosition);
			var justFinished:Bool = (lastInRamp && !inRamp);
			lastInRamp = inRamp;

			if (justFinished)
			{
				// 过渡到位：立刻显示最终值 + 黄闪，并重置轮询状态
				refreshBpmText(Conductor.getBPMFromSeconds(Conductor.songPosition), 2);
				bpmDisplayTime = 0;
				bpmRampFlashTime = BPM_FLASH_DURATION; // 黄闪期间颜色渐变回白
				bpmCheckAccum = 0;
				var endSeg = Conductor.getBPMFromSeconds(Conductor.songPosition);
				lastBPM = endSeg.bpm;
				lastBpmRampEnd = getRampEnd(endSeg);
			}
			else if (bpmRampFlashTime < 0)
			{
				// 非黄闪期间：过渡中每帧刷新（数字平滑滚动），非过渡 100ms 轮询
				var checkInterval:Float = inRamp ? 16 : 100;
				bpmCheckAccum += elapsed * 1000;
				if (bpmCheckAccum >= checkInterval)
				{
					bpmCheckAccum %= checkInterval;
					var seg = Conductor.getBPMFromSeconds(Conductor.songPosition);
					var currentBPM = seg.bpm;
					var rampEnd:Null<Float> = getRampEnd(seg);
					if (inRamp || currentBPM != lastBPM || rampEnd != lastBpmRampEnd)
					{
						refreshBpmText(seg, inRamp ? 1 : 0);
						bpmDisplayTime = 0;
					}
					lastBPM = currentBPM;
					lastBpmRampEnd = rampEnd;
				}
			}
		}

		// 黄闪倒计时：颜色每帧由黄渐变到白；到点后切回普通白色文本并移除标记
		if (bpmRampFlashTime >= 0)
		{
			bpmRampFlashTime -= elapsed;
			if (bpmRampFlashTime < 0)
			{
				if (FlxG.sound.music != null)
					refreshBpmText(Conductor.getBPMFromSeconds(Conductor.songPosition), 0);
			}
			else updateBpmFlashColor();
		}

		// 更新BPM提示显示/隐藏
		if (bpmDisplayTime >= 0)
		{
			// 每帧同步位置到进度条底边：初始显示时播放器可能还没完成首次 layout，
			// 靠这里兜底，保证 BPM 始终贴住进度条而非 diffText。
			bpmText.x = FlxG.width - bpmText.width - 6;
			bpmText.y = player.progressBarBottomY + 4;
			bpmTextBG.x = bpmText.x - 10;
			bpmTextBG.y = bpmText.y - 5;

			bpmDisplayTime += elapsed;
			if (bpmDisplayTime < 1.0) // 显示1秒
			{
				bpmText.alpha = 1;
				bpmTextBG.alpha = 0.6;
			}
			else if (bpmDisplayTime < 1.5) // 0.5秒淡出
			{
				var fade = (bpmDisplayTime - 1.0) / 0.5;
				bpmText.alpha = 1 - fade;
				bpmTextBG.alpha = 0.6 * (1 - fade);
			}
			else
			{
				bpmText.alpha = 0;
				bpmTextBG.alpha = 0;
			}
		}

		// 背景缩放Lerp动画（从1.05过渡回1）
		if (bg != null && bg.scale.x > 1.0)
		{
			bgBeatElapsed += elapsed;

			// 计算插值进度 (0-1)
			bgScaleLerp = Math.min(bgBeatElapsed / bgBeatDuration, 1.0);

			// 使用立方缓出函数使过渡更自然
			var easedProgress = 1 - Math.pow(1 - bgScaleLerp, 3);
			var scale = FlxMath.lerp(1.05, 1.0, easedProgress);
			bg.scale.set(scale, scale);
		}

		// 图标缩放Lerp动画（从1.1过渡回1）
		if (iconArray != null && iconArray[curSelected] != null && iconArray[curSelected].scale.x > 1.0)
		{
			iconBeatElapsed += elapsed;

			// 计算插值进度 (0-1)
			iconScaleLerp = Math.min(iconBeatElapsed / iconBeatDuration, 1.0);

			// 使用立方缓出函数使过渡更自然
			var easedProgress = 1 - Math.pow(1 - iconScaleLerp, 3);
			var scale = FlxMath.lerp(1.1, 1.0, easedProgress);
			iconArray[curSelected].scale.set(scale, scale);
		}

		lerpScore = Math.floor(FlxMath.lerp(intendedScore, lerpScore, Math.exp(-elapsed * 24)));
		lerpRating = FlxMath.lerp(intendedRating, lerpRating, Math.exp(-elapsed * 12));

		if (Math.abs(lerpScore - intendedScore) <= 10)
			lerpScore = intendedScore;
		if (Math.abs(lerpRating - intendedRating) <= 0.01)
			lerpRating = intendedRating;

		// 用无临时数组的方式格式化评分百分比，减少每帧 GC 压力
		var ratingStr:String = buildRatingString(lerpRating);

		var shiftMult:Int = 1;
		if ((FlxG.keys.pressed.SHIFT || touchPad.buttonZ.pressed) && !player.playingMusic)
			shiftMult = 3;

		if (!player.playingMusic && !typingSearch && songs.length > 0 && !Controls.instance.isInSubstate)
		{
			// scoreText.text = LanguageBasic.getPhrase('personal_best', 'PERSONAL BEST: {1} ({2}%)', [lerpScore, ratingSplit.join('.')]);
			// 值未变化时不要重设 text，避免每帧重建 FlxText 位图（主要 GC / 重绘来源）
			var scoreStr:String = _scorePrefix + ' ' + lerpScore + ' (' + ratingStr + '%)';
			if (scoreText.text != scoreStr)
				scoreText.text = scoreStr;
			positionHighscore();

			if (songs.length > 1)
			{
				if (FlxG.keys.justPressed.HOME)
				{
					curSelected = 0;
					changeSelection();
					holdTime = 0;
				}
				else if (FlxG.keys.justPressed.END)
				{
					curSelected = songs.length - 1;
					changeSelection();
					holdTime = 0;
				}
				if (controls.UI_UP_P)
				{
					changeSelection(-shiftMult);
					holdTime = 0;
				}
				if (controls.UI_DOWN_P)
				{
					changeSelection(shiftMult);
					holdTime = 0;
				}

				if (controls.UI_DOWN || controls.UI_UP)
				{
					var checkLastHold:Int = Math.floor((holdTime - 0.5) * 10);
					holdTime += elapsed;
					var checkNewHold:Int = Math.floor((holdTime - 0.5) * 10);

					if (holdTime > 0.5 && checkNewHold - checkLastHold > 0)
						changeSelection((checkNewHold - checkLastHold) * (controls.UI_UP ? -shiftMult : shiftMult));
				}

				if (FlxG.mouse.wheel != 0 && !isMouseOverTabBar())
				{
					FlxG.sound.play(Paths.sound('scrollMenu'), 0.2);
					changeSelection(-shiftMult * FlxG.mouse.wheel, false);
				}
			}

			if (controls.UI_LEFT_P && !typingSearch)
			{
				changeDiff(-1);
				_updateSongLastDifficulty();
			}
			else if (controls.UI_RIGHT_P && !typingSearch)
			{
				changeDiff(1);
				_updateSongLastDifficulty();
			}
		}

		// 搜索框聚焦时按确认键：仅取消焦点（本次按键不参与选歌，避免误触），恢复列表操作
		if (typingSearch && controls.ACCEPT && haxeSearchField != null)
			haxeSearchField.focus = false;

		if (controls.BACK && !Controls.instance.isInSubstate)
		{
			var wasTyping:Bool = typingSearch || (FlxG.game.ticks - lastTypingTick) < 250;
			if (wasTyping)
			{
				// 搜索框聚焦时：仅 ESC 取消焦点；BACKSPACE 交给输入框删除字符，二者均不返回主菜单
				if (FlxG.keys.justPressed.ESCAPE && haxeSearchField != null && haxeSearchField.focus)
					haxeSearchField.focus = false;
			}
			else if (player.playingMusic)
			{
				stopPreviewFully();
			}
			else
			{
				persistentUpdate = false;
				FlxG.sound.play(Paths.sound('cancelMenu'));
				MusicBeatState.switchState(new MainMenuState());
			}
		}

		if ((FlxG.keys.justPressed.CONTROL || touchPad.buttonC.justPressed) && !player.playingMusic)
		{
			persistentUpdate = false;
			openSubState(new GameplayChangersSubstate());
			removeTouchPad();
		}
		else if ((FlxG.keys.justPressed.SPACE || touchPad.buttonX.justPressed || mediaAutoPlay) && !typingSearch && songs.length > 0)
		{
			mediaAutoPlay = false; // 消费一次，避免重复触发
			if (instPlaying != curSelected && !player.playingMusic)
			{
				// 切换试听新歌前，释放上一次试听累积的音频缓存，避免多首歌音频永久驻留
				clearPreviewSounds();
				destroyFreeplayVocals();
				FlxG.sound.music.volume = 0;

				Mods.currentModDirectory = songs[curSelected].folder;
				var songLowercase:String = songs[curSelected].songName.toLowerCase();
				var poop:String = Highscore.formatSong(songLowercase, curDifficulty);
				var songData:SwagSong = null;
				var __chartT0:Float = haxe.Timer.stamp();
				try
				{
					songData = getCachedSongData(songs[curSelected].folder, poop, songLowercase);
				}
				catch (e:haxe.Exception)
				{
					// 谱面解析异常（如 JSON 损坏）时的错误处理
					var errorStr:String = e.message;
					if (errorStr.contains('There is no TEXT asset with an ID of'))
						errorStr = 'Missing file: ' + errorStr.substring(errorStr.indexOf(songLowercase), errorStr.length - 1);
					else
						errorStr += '\n\n' + e.stack;

					missingText.text = 'ERROR WHILE LOADING CHART:\n$errorStr';
					missingText.screenCenter(Y);
					missingText.visible = true;
					missingTextBG.visible = true;
					FlxG.sound.play(Paths.sound('cancelMenu'));
					chartInfoBG.visible = false;
					chartInfoTitle.visible = false;
					chartInfoText.visible = false;
					_chartInfoBuilt = false;

					// 必须调用 super.update 推进虚拟按键的 input.update()（JUST_PRESSED→PRESSED），
					// 否则 buttonX.justPressed 会一直为 true，错误分支每帧重复执行导致卡死 + 反复 cancelMenu
					updateTexts(elapsed);
					super.update(elapsed);
					return;
				}

				trace('[FREEPLAY] chart parse: ' + Math.round((haxe.Timer.stamp() - __chartT0) * 1000) + 'ms');

				if (songData == null) {
					// 显示错误信息（两行：主错误 + 实际尝试过的文件名）
					missingText.text = getChartMissingMessage(poop);
					missingText.screenCenter(Y);
					missingText.visible = true;
					missingTextBG.visible = true;
					FlxG.sound.play(Paths.sound('cancelMenu'));
					chartInfoBG.visible = false;
					chartInfoTitle.visible = false;
					chartInfoText.visible = false;
					_chartInfoBuilt = false;

					// 必须调用 super.update 推进虚拟按键的 input.update()（JUST_PRESSED→PRESSED），
					// 否则 buttonX.justPressed 会一直为 true，错误分支每帧重复执行导致卡死 + 反复 cancelMenu
					updateTexts(elapsed);
					super.update(elapsed);
					return;
				}

						buildChartInfo(songData);

						// 设置Conductor的BPM信息以支持beat检测
						Conductor.bpm = PlayState.SONG.bpm;
						Conductor.mapBPMChanges(PlayState.SONG);

				// 显示初始BPM（用当前时间点的段，开播即在过渡中也能显示箭头+趋势色）
				var initSeg = Conductor.getBPMFromSeconds(Conductor.songPosition);
				refreshBpmText(initSeg, getRampEnd(initSeg) != null ? 1 : 0);
				bpmDisplayTime = 0;
				bpmCheckAccum = 0;
				lastBPM = initSeg.bpm; // 避免开播瞬间重复刷新
				lastBpmRampEnd = getRampEnd(initSeg);
				lastInRamp = Conductor.isInBpmRamp(Conductor.songPosition);
				bpmRampFlashTime = -1;
				lastBeatHit = -1; // 重置beat检测

			// 先确定这首歌所属音频目录：优先用当前歌曲登记的 folder，缺失再用 findModWithSong 兜底，
			// 与 PlayState 一致；Inst 与人声统一从 audioModDir 用 loadSongAudio 加载（不回退 funkin）。
			// 存在性探测只查文件系统，绝不 loadSongAudio —— 原实现会把整段 Inst/Voices 解码进
			// currentTrackedSounds 且不登记释放，浏览期间音频缓存只增不减。
			function modHasAudio(mod:String, song:String, fileBase:String):Bool
			{
				return Paths.songAudioExists(song, fileBase, mod);
			}

			// 探测某 mod 是否含有该曲音频：含 SpecialInst/SpecialVocal 的带后缀文件也算。
			function modHasSong(mod:String, song:String):Bool
			{
				if (modHasAudio(mod, song, 'Inst') || modHasAudio(mod, song, 'Voices')) return true;
				var si:String = (PlayState.SONG.specialInst != null && PlayState.SONG.specialInst.length > 0) ? PlayState.SONG.specialInst : null;
				var sv:String = (PlayState.SONG.specialVocal != null && PlayState.SONG.specialVocal.length > 0) ? PlayState.SONG.specialVocal : null;
				if (si != null && modHasAudio(mod, song, 'Inst-$si')) return true;
				if (sv != null && modHasAudio(mod, song, 'Voices-$sv')) return true;
				return false;
			}

			function findModWithSong(song:String):String
			{
				if (_audioModCache.exists(song))
					return _audioModCache.get(song);
				var found:String = '';
				#if MODS_ALLOWED
				for (mod in Mods.getModDirectories())
				{
					if (modHasSong(mod, song))
					{
						found = mod;
						break;
					}
				}
				#end
				_audioModCache.set(song, found);
				return found;
			}

			var audioModDir:String = songs[curSelected].folder;
			if (!modHasSong(audioModDir, PlayState.SONG.song))
				audioModDir = findModWithSong(PlayState.SONG.song);
			if (audioModDir == null) audioModDir = '';

		#if android
		// ★ 原生试听后端：全程 Java MediaPlayer，Haxe 不加载任何声音。
		// 计算 Inst/人声路径后交给引擎，跳过下面全部 OpenAL 加载逻辑。
		if (backend.NativePreviewController.isEnabled())
		{
			startNativePreview(audioModDir);
		}
		else
		#end
		if (PlayState.SONG.needsVoices)
		{
			// 记录玩家侧实际加载的人声，供对手侧做合并轨判重
			var playerPreviewSound:Sound = null;

			// 优先：角色指定(postfix) > Voices-Player / Voices-Opponent > 无后缀合并 Voices
				function tryVoices(postfix:String):Sound
				{
					var fileBase:String = 'Voices';
					if (postfix != null) fileBase += '-' + postfix;
					// 追加 SpecialVocal 后缀，与 Inst 的 specialInst 对称：
					// 优先 Voices-{角色}-SpecialVocal > Voices-Player/Opponent-SpecialVocal > Voices-SpecialVocal，命中即止（任一存在即可）。
					if (PlayState.SONG.specialVocal != null && PlayState.SONG.specialVocal.length > 0)
						fileBase += '-' + PlayState.SONG.specialVocal;
					var fp:String = Paths.getSongAudioPath(PlayState.SONG.song, fileBase, audioModDir);
					trackPreviewSound(fp);
					// 试听走流式加载：只读文件头 + 播放时按缓冲补数据，避免整首解码造成进/切歌卡顿
					return Paths.loadSongAudioStream(PlayState.SONG.song, fileBase, audioModDir);
				}

				vocals = new FlxSound();
				try
				{
					var playerVocalPostfix = getVocalFromCharacter(PlayState.SONG.player1);
					// 使用character名称作为vocal postfix，而不是固定的'Player'
					if (playerVocalPostfix == null || playerVocalPostfix.length < 1)
						playerVocalPostfix = PlayState.SONG.player1;

					var loadedVocals:Sound = tryVoices(playerVocalPostfix);
					if (loadedVocals == null) loadedVocals = tryVoices('Player');
					if (loadedVocals == null) loadedVocals = tryVoices(null);

				if (loadedVocals != null && loadedVocals.length > 0)
				{
					playerPreviewSound = loadedVocals;
					vocals.loadEmbedded(loadedVocals);
						FlxG.sound.list.add(vocals);
						vocals.persist = vocals.looped = true;
						vocals.volume = 0.8;
						vocals.play();
						vocals.pause();
					}
					else
						vocals = FlxDestroyUtil.destroy(vocals);
				}
				catch (e:Dynamic)
				{
					vocals = FlxDestroyUtil.destroy(vocals);
				}

				opponentVocals = new FlxSound();
					try
					{
						var oppVocalPostfix = getVocalFromCharacter(PlayState.SONG.player2);
						// 使用character名称作为vocal postfix，而不是固定的'Opponent'
						if (oppVocalPostfix == null || oppVocalPostfix.length < 1)
							oppVocalPostfix = PlayState.SONG.player2;

						var loadedVocals:Sound = tryVoices(oppVocalPostfix);
						if (loadedVocals == null) loadedVocals = tryVoices('Opponent');
						// 不回退到无后缀 Voices：那是玩家侧已加载的合并轨，重复加载会让预览人声叠加
						if (loadedVocals != null && loadedVocals == playerPreviewSound) loadedVocals = null;

							if (loadedVocals != null && loadedVocals.length > 0)
							{
								opponentVocals.loadEmbedded(loadedVocals);
								FlxG.sound.list.add(opponentVocals);
								opponentVocals.persist = opponentVocals.looped = true;
								opponentVocals.volume = 0.8;
								opponentVocals.play();
								opponentVocals.pause();
							}
							else
								opponentVocals = FlxDestroyUtil.destroy(opponentVocals);
						}
						catch (e:Dynamic)
						{
							opponentVocals = FlxDestroyUtil.destroy(opponentVocals);
						}
				}

				var instFileBase:String = (PlayState.SONG.specialInst != null && PlayState.SONG.specialInst.length > 0) ? 'Inst-${PlayState.SONG.specialInst}' : 'Inst';
				var instPath:String = Paths.getSongAudioPath(PlayState.SONG.song, instFileBase, audioModDir);
				trackPreviewSound(instPath);
				FlxG.sound.playMusic(Paths.loadSongAudioStream(PlayState.SONG.song, instFileBase, audioModDir), 0.8);
				// 仅单曲循环模式让音乐自身 loop；列表/顺序模式靠 onComplete 切歌
				#if android
				FlxG.sound.music.looped = (mobile.backend.MobileUtil.getFreeplayPlayMode() == 0);
				#end
				FlxG.sound.music.pause();
				instPlaying = curSelected;

			player.playingMusic = true;
			player.curTime = 0;
			player.switchPlayMusic();
			#if android
			// 原生后端：play 命令已让引擎开始播放，不能再写 resume 覆盖掉 play。
			if (!nativePreviewActive) player.pauseOrResume(true);
			#else
			player.pauseOrResume(true);
			#end

			// 播放预览时不隐藏鼠标：播放器里有可点击的按钮，桌面端需要能看到光标
			// 播放预览时一并隐藏顶部 Tab 栏 / 搜索框与模组名文本
			setHaxeTopBarVisible(false);
			modText.visible = false;

				// 重置BPM检测，并显示初始BPM
				lastBPM = -1;
				lastBpmRampEnd = null;
				lastInRamp = false;
				bpmRampFlashTime = -1;
				bpmDisplayTime = -1;

				// 播完回调：按播放模式决定单曲重播 / 下一首 / 顺序停止
				FlxG.sound.music.onComplete = function()
				{
					lastBeatHit = -1;
					#if android
					var mode:Int = mobile.backend.MobileUtil.getFreeplayPlayMode();
					if (mode == 0)
					{
						// 单曲循环：音乐自身 loop 已处理，这里只重置
						return;
					}
					if (mode == 2 && curSelected >= songs.length - 1)
					{
						// 顺序播放且最后一首：彻底停止
						stopPreviewFully();
						return;
					}
					// 列表循环 / 顺序未到末尾：停当前、切下一首、下一帧续播
					stopPreviewForMediaNav();
					changeSelection(1);
					mediaAutoPlay = true;
					#end
				};
			}
			else if (instPlaying == curSelected && player.playingMusic)
			{
				player.pauseOrResume(!player.playing);
			}
		}
		else if ((convertingPending || controls.ACCEPT) && !player.playingMusic && !typingSearch && songs.length > 0 && !Controls.instance.isInSubstate)
		{
			persistentUpdate = false;

			// 显式设置当前mod目录，确保谱面文件路径正确
			Mods.currentModDirectory = songs[curSelected].folder;

			var songLowercase:String;
			var poop:String;

			if (convertingPending)
			{
				// 上一帧已显示提示：用排队时锁定的参数，不让等待期间的滚动改变目标
				songLowercase = pendingSongLower;
				poop = pendingPoop;
				convertingPending = false;
				convertingText.visible = false;
				loadSelectedSongNow(songLowercase, poop);
				return;
			}

			songLowercase = Paths.formatToSongPath(songs[curSelected].songName);
			poop = Highscore.formatSong(songLowercase, curDifficulty);
			var cacheKey:String = songs[curSelected].folder + '_' + poop;

			// 后台预解析已停用，转谱只在确定游玩时同步进行。
			// 若该谱面尚未缓存（需要 parseJSON + convert，可能耗时数百 ms~数秒），
			// 先显示"正在转谱"提示并排到下一帧执行，让提示至少渲染一帧，
			// 避免玩家对着静止画面误以为卡死。已缓存则直接加载，无提示、无延迟。
			if (!_songDataCache.exists(cacheKey))
			{
				convertingPending = true;
				pendingSongLower = songLowercase;
				pendingPoop = poop;
				convertingText.visible = true;
				convertingText.text = Language.getWithFallback('freeplay_converting_chart', 'Converting chart, please wait...');
				convertingText.screenCenter(X);
				FlxG.sound.play(Paths.sound('scrollMenu'));
				// 本帧不再继续，下一帧 update 会带着 pending 标记再次进入此分支
				super.update(elapsed);
				return;
			}

			loadSelectedSongNow(songLowercase, poop);
		}
		else if ((controls.RESET || touchPad.buttonY.justPressed) && !player.playingMusic && !typingSearch && songs.length > 0 && !Controls.instance.isInSubstate)
		{
			persistentUpdate = false;
			openSubState(new ResetScoreSubState(songs[curSelected].songName, curDifficulty, songs[curSelected].songCharacter));
			removeTouchPad();
			FlxG.sound.play(Paths.sound('scrollMenu'));
		}

		// Replay loading entry point: F7 loads latest saved replay (if exists)
		#if FEATURE_FILESYSTEM
		// 只在按下F7时扫描回放文件，而不是每帧都扫描
		if (FlxG.keys.justPressed.F7 && !player.playingMusic && songs.length > 0)
			loadReplay();
		#end

		updateModText();
		updateTexts(elapsed);
		super.update(elapsed);
	}

	/**
	 * 加载当前选中曲目与难度的最新回放（等价于桌面端 F7 的触发逻辑）
	 * 供 F7 与右上角 E 键按钮共用
	 */
	#if FEATURE_FILESYSTEM
	private function loadReplay():Void
	{
		if (songs.length == 0)
			return;
		var moddirLoad:String = (Mods.currentModDirectory != null && Mods.currentModDirectory.length > 0) ? Mods.currentModDirectory : 'global';
			var replayFolderLoad:String = Paths.mods(moddirLoad + '/replay');
			// 模组目录名可能带空格 / 大小写差异（Android 大小写敏感），还原成磁盘真实路径
			if (ClientPrefs.data.modPathCompat)
			{
				var resolvedReplayDir:String = Paths.resolveModPath(replayFolderLoad);
				if (resolvedReplayDir != null) replayFolderLoad = resolvedReplayDir;
			}
			if (FileSystem.exists(replayFolderLoad))
			{
				var filesLoad:Array<String> = FileSystem.readDirectory(replayFolderLoad);
				if (filesLoad != null && filesLoad.length > 0)
				{
					// Get currently selected song name (formatted)
					var currentSongName:String = Paths.formatToSongPath(songs[curSelected].songName);

					// Get currently selected difficulty name
					var currentDifficultyName:String = Difficulty.getString(curDifficulty, false);

					// 收集所有匹配当前曲目+难度的回放（按修改时间降序排序）
					var matchedList:Array<Dynamic> = [];
					var latest:String = null;
					var latestM:Float = -1;
					var savedSongName:String = null;
					for (f in filesLoad)
					{
						if (!f.endsWith('.replay.json'))
							continue;

						var p = replayFolderLoad + '/' + f;
						try
						{
							var content:String = File.getContent(p);
							var obj:Dynamic = Json.parse(content);
							var meta:Dynamic = Reflect.field(obj, 'meta');
							if (meta != null && Reflect.hasField(meta, 'song'))
							{
								var replaySongName:String = Reflect.field(meta, 'song');
								var chartPath:Dynamic = (meta != null && Reflect.hasField(meta, 'chartPath')) ? Reflect.field(meta, 'chartPath') : null;
								var replayDifficulty:String = getDifficultyFromChartPath(chartPath, meta);

								// Check if replay matches current song and difficulty
								if (Paths.formatToSongPath(replaySongName) == currentSongName && replayDifficulty == currentDifficultyName)
								{
									var s = FileSystem.stat(p);
									var m:Float = 0;
									if (s != null && Reflect.hasField(s, 'mtime'))
									{
										var mt = Reflect.field(s, 'mtime');
										if (Std.isOfType(mt, Date))
											m = mt.getTime();
										else
											m = Std.parseFloat(Std.string(mt));
									}
									matchedList.push({path: p, mtime: m, name: f, meta: meta,
										replayVersion: (obj != null && Reflect.hasField(obj, 'replayVersion')) ? Reflect.field(obj, 'replayVersion') : null,
										kathyVersion: (obj != null && Reflect.hasField(obj, 'kathyVersion')) ? Reflect.field(obj, 'kathyVersion') : null});
									if (m > latestM)
									{
										latestM = m;
										latest = p;
										savedSongName = replaySongName;
									}
								}
							}
						}
						catch (e:Dynamic)
						{
							trace('Failed to read replay file ${f}: ' + e);
						}
					}
					matchedList.sort((a:Dynamic, b:Dynamic) -> (Reflect.field(b, 'mtime') > Reflect.field(a, 'mtime') ? 1 : (Reflect.field(b, 'mtime') < Reflect.field(a, 'mtime') ? -1 : 0)));

					if (latest != null)
					{
						// 多个匹配回放时，弹出选择框让玩家挑选
						if (matchedList.length > 1)
						{
							openReplayPicker(matchedList);
							return;
						}
						// Load and play the replay（单条与回放列表选择共用）
						playReplay(latest);
					}
					else
					{
						// Show prompt: current song and difficulty have no replay
						missingText.text = Language.get('freeplay_replay_none', [songs[curSelected].songName, currentDifficultyName]);
						missingText.screenCenter(Y);
						missingText.visible = true;
						missingTextBG.visible = true;
					}
				}
			}
		}
		#end

	/**
	 * 播放指定的回放文件（单条回放与回放列表选择共用）
	 */
	#if FEATURE_FILESYSTEM
	private function playReplay(replayPath:String):Void
	{
		try
		{
			var content:String = File.getContent(replayPath);
			var obj:Dynamic = Json.parse(content);
			var replayArr = Reflect.field(obj, 'replay');
			var meta:Dynamic = Reflect.field(obj, 'meta');
			var chartPath:Dynamic = (meta != null && Reflect.hasField(meta, 'chartPath')) ? Reflect.field(meta, 'chartPath') : null;
			var savedM:Dynamic = (meta != null && Reflect.hasField(meta, 'chartMTime')) ? Reflect.field(meta, 'chartMTime') : null;
			var warn:Bool = false;
			if (chartPath != null && FileSystem.exists(chartPath))
			{
				var s2 = FileSystem.stat(chartPath);
				var curM = (s2 != null && Reflect.hasField(s2, 'mtime')) ? Reflect.field(s2, 'mtime') : null;
				if (savedM != null && curM != null && Std.string(savedM) != Std.string(curM))
					warn = true;
			}
			else
				warn = true;
			// 谱面匹配时直接进入游玩，不弹"是否开始回放"确认框；
			// 仅在谱面自保存后已变更（可能不同步）时才弹出警告确认，避免误收看信息一闪而过。
			if (warn)
				openReplayConfirm(replayPath, warn, replayArr, meta);
			else
				doPlayReplay(replayArr, meta);
			}
			catch (e:Dynamic)
			{
				trace('Failed to load replay: ' + e);
			}
	}

	/**
	 * 播放已解析的回放数据（单条回放与回放列表选择共用）。
	 * 加载谱面并切换到游玩状态，不弹二次确认。
	 */
	#if FEATURE_FILESYSTEM
	private function doPlayReplay(replayArr:Dynamic, meta:Dynamic):Void
	{
		// Set pending replay data and load song
		PlayState.pendingReplayData = replayArr;
		PlayState.shouldStartReplay = true;
		// 提取并保存判定设置
		if (meta != null && Reflect.hasField(meta, 'judgmentSettings'))
			PlayState.replayJudgmentSettings = Reflect.field(meta, 'judgmentSettings');
		else
			PlayState.replayJudgmentSettings = null;
		// 提取并保存游戏设置
		if (meta != null && Reflect.hasField(meta, 'gameplaySettings'))
			PlayState.replayGameplaySettings = Reflect.field(meta, 'gameplaySettings');
		else
			PlayState.replayGameplaySettings = null;

		// 显式设置当前mod目录，确保谱面文件路径正确
		Mods.currentModDirectory = songs[curSelected].folder;

		var songLowercase:String = Paths.formatToSongPath(songs[curSelected].songName);
		var poop:String = Highscore.formatSong(songLowercase, curDifficulty);
		var songData:SwagSong = getCachedSongData(songs[curSelected].folder, poop, songLowercase);

		if (songData == null) {
			// 显示错误信息
			missingText.text = Language.get('freeplay_error_chart_replay', [poop]);
			missingText.screenCenter(Y);
			missingText.visible = true;
			missingTextBG.visible = true;
			FlxG.sound.play(Paths.sound('cancelMenu'));
			return;
		}

		PlayState.isStoryMode = false;
		PlayState.storyDifficulty = curDifficulty;
		// 桌面端：开始游玩（回放）时隐藏鼠标
		#if desktop
		FlxG.mouse.visible = false;
		#end
		LoadingState.prepareToSong();
		LoadingState.loadAndSwitchState(new PlayState());
	}
	#end

	/**
	 * 播放回放前的二次确认框：每次通过 E 键或选择界面 Play 按钮播放回放时统一调用。
	 * 在真正进入游玩前展示回放名称，若谱面自保存后已变更（可能不同步）则叠加警告，
	 * 让玩家决定是继续播放还是取消，避免信息一闪而过直接跳转游玩。
	 */
	#if FEATURE_FILESYSTEM
	private function openReplayConfirm(replayPath:String, warn:Bool, replayArr:Dynamic, meta:Dynamic):Void
	{
		// 从路径中提取回放文件名，去掉 .replay.json 后缀，仅保留 <song>-<timestamp> 部分
		var fname:String = replayPath;
		var sIdx:Int = fname.lastIndexOf('/');
		if (sIdx >= 0)
			fname = fname.substr(sIdx + 1);
		if (StringTools.endsWith(fname, '.replay.json'))
			fname = fname.substr(0, fname.length - '.replay.json'.length);

		var msg:String = Language.get('freeplay_replay_confirm_msg', [fname]);
		msg += '\n' + Language.get('freeplay_replay_play_question');
		if (warn)
			msg += '\n\n' + Language.get('freeplay_replay_warn_msg');

		var titleKey:String = warn ? 'freeplay_replay_warn_title' : 'freeplay_replay_confirm_title';
		var sizeY:Float = warn ? 240 : 190;
		openSubState(new BasePrompt(500, sizeY, Language.get(titleKey),
			function(state:BasePrompt) {
				var msgText:FlxText = new FlxText(0, state.bg.y + 60, 460, msg, 14);
				msgText.font = Paths.font(Language.get('uitab_font'));
				msgText.alignment = CENTER;
				msgText.color = warn ? FlxColor.ORANGE : FlxColor.WHITE;
				msgText.screenCenter(X);
				msgText.cameras = state.cameras;
				state.add(msgText);

				var yesBtn:PsychUIButton = new PsychUIButton(0, state.bg.y + state.bg.height - 60, Language.get('freeplay_replay_play'), function()
				{
					state.close();
					doPlayReplay(replayArr, meta);
				}, 200, 40);
				yesBtn.cameras = state.cameras;
				yesBtn.screenCenter(X);
				yesBtn.x -= 110;
				state.add(yesBtn);

				var noBtn:PsychUIButton = new PsychUIButton(0, state.bg.y + state.bg.height - 60, Language.get('freeplay_replay_cancel'), function()
				{
					state.close();
				}, 200, 40);
				noBtn.normalStyle.bgColor = FlxColor.RED;
				noBtn.normalStyle.textColor = FlxColor.WHITE;
				noBtn.cameras = state.cameras;
				noBtn.screenCenter(X);
				noBtn.x += 110;
				state.add(noBtn);
			}
		));
	}
	#end

	/**
	 * 当一首曲目存在多个回放时，弹出选择框让玩家挑选要播放的回放。
	 * 实际 UI 在 substates/ReplayPickerSubState.hx。
	 */
	private function openReplayPicker(matchedList:Array<Dynamic>):Void
	{
		if (matchedList == null || matchedList.length == 0)
			return;
		openSubState(new substates.ReplayPickerSubState(matchedList, function(path:String) {
			playReplay(path);
		}));
	}
	#end


	function getVocalFromCharacter(char:String)
	{
		try
		{
			var path:String = Paths.getPath('characters/$char.json', TEXT);
			#if MODS_ALLOWED
			var character:Dynamic = Json.parse(File.getContent(path));
			#else
			var character:Dynamic = Json.parse(Assets.getText(path));
			#end
			return character.vocals_file;
		}
		catch (e:Dynamic)
		{
		}
		return null;
	}

	public static function destroyFreeplayVocals()
	{
		if (vocals != null)
			vocals.stop();
		vocals = FlxDestroyUtil.destroy(vocals);

		if (opponentVocals != null)
			opponentVocals.stop();
		opponentVocals = FlxDestroyUtil.destroy(opponentVocals);
	}

	// 记录当前试听加载过的音频绝对路径，供后续释放缓存
	public static function trackPreviewSound(file:String):Void
	{
		if (file != null && file.length > 0 && !_previewSoundFiles.contains(file))
			_previewSoundFiles.push(file);
	}

	// 释放当前试听累积的所有音频缓存并清空记录（保留正在播放的引用交由 GC 处理）
	public static function clearPreviewSounds():Void
	{
		for (f in _previewSoundFiles)
			Paths.releaseSoundCache(f);
		_previewSoundFiles = [];
	}

	function changeDiff(change:Int = 0)
	{
		if (player.playingMusic)
			return;
		if (songs.length == 0)
			return;

		curDifficulty = FlxMath.wrap(curDifficulty + change, 0, Difficulty.list.length - 1);
		#if !switch
		var ratingSongName:String = Paths.formatToSongPath(songs[curSelected].songName);
		intendedScore = Highscore.getScore(ratingSongName, curDifficulty);
		intendedRating = Highscore.getRating(ratingSongName, curDifficulty);
		#end

		lastDifficultyName = Difficulty.getString(curDifficulty, false);
		var displayDiff:String = Difficulty.getString(curDifficulty);
		if (Difficulty.list.length > 1)
			diffText.text = '< ' + displayDiff.toUpperCase() + ' >';
		else
			diffText.text = displayDiff.toUpperCase();

		positionHighscore();
		missingText.visible = false;
		missingTextBG.visible = false;
		
		// 更新底部回放文本（因为难度可能变化，回放的可用性也会变化）
		updateReplayBottomText(true); // 强制更新，确保切换难度时立即刷新
	}

	#if android
	/**
	 * 为单曲推算 Inst/人声路径（列表阶段用，零磁盘 IO 避免首帧卡顿）。
	 * 人声字段返回多个候选路径用 ';' 分隔，由 Java 端挑选实际存在的那个；
	 * 这样 Haxe 侧不做任何 FileSystem.exists，构建整个列表只是字符串拼接。
	 */
	function nativeTrackPaths(song:String, modDir:String):{inst:String, vocal:String}
	{
		var instBase:String = 'Inst';
		if (song == PlayState.SONG.song
			&& PlayState.SONG.specialInst != null && PlayState.SONG.specialInst.length > 0)
			instBase = 'Inst-${PlayState.SONG.specialInst}';

		// 人声候选（按优先级），不做 exists 检查，交给 Java 挑
		var vocalCandidates:Array<String> = [];
		if (song == PlayState.SONG.song && !PlayState.SONG.needsVoices)
		{
			// 当前曲明确无人声
		}
		else
		{
			var sv:String = '';
			if (song == PlayState.SONG.song && PlayState.SONG.specialVocal != null
				&& PlayState.SONG.specialVocal.length > 0)
				sv = '-' + PlayState.SONG.specialVocal;
			var p1:String = '';
			if (song == PlayState.SONG.song)
			{
				p1 = getVocalFromCharacter(PlayState.SONG.player1);
				if (p1 == null || p1.length < 1) p1 = PlayState.SONG.player1;
			}
			var postfixes:Array<String> = (p1.length > 0) ? [p1, 'Player', ''] : ['Voices-Player', 'Voices-Opponent', ''];
			for (pf in postfixes)
			{
				var fb:String = 'Voices';
				if (pf.length > 0) fb += '-' + pf;
				fb += sv;
				vocalCandidates.push(Paths.getSongAudioPath(song, fb, modDir));
			}
		}
		var vocal:String = vocalCandidates.length > 0 ? vocalCandidates.join(';') : '-';
		return {inst: Paths.getSongAudioPath(song, instBase, modDir), vocal: vocal};
	}

	/** 原生试听后端启用时：把整个播放列表交给 Java 引擎，Haxe 不加载声音 */
	function startNativePreview(audioModDir:String):Void
	{
		// 构建当前筛选列表：每首的曲名/模组/Inst路径/人声路径/封面图标候选。
		// 图标用 iconCandidates 纯字符串拼接（零 fileExists、不卡主线程），推多个候选路径用 ';'
		// 分隔，Java 端遍历挑存在的那个。这样后台切歌 Java 自己就能换封面，不依赖 Haxe tick。
		var list:Array<{title:String, mod:String, inst:String, vocal:String, icon:String}> = [];
		for (m in songs)
		{
			if (m == null) continue;
			var modDir:String = (m.folder != null && m.folder.length > 0) ? m.folder : '';
			if (modDir.length == 0) modDir = audioModDir;
			var paths = nativeTrackPaths(m.songName, modDir);
			var icons:String = backend.FreeplayMediaController.iconCandidates(m.songCharacter, modDir);
			list.push({title: m.songName, mod: m.folder, inst: paths.inst, vocal: paths.vocal, icon: icons});
		}

		backend.NativePreviewController.start(list, curSelected);
		// 媒体卡片通知服务也要启动（原生分支跳过了 updateMediaCard 里的原启动逻辑）
		backend.FreeplayMediaController.start();
		backend.NativePreviewController.playIndex(curSelected, 0, 1.0);
		instPlaying = curSelected;
		nativePreviewActive = true;
	}
	#end

	/**
	 * 媒体卡片驱动：由内置播放器状态自动启停原生媒体通知，
	 * 并消费通知按钮的上一曲/下一曲/播放暂停命令。
	 * 非 Android 平台控制器是空实现，无副作用。
	 */
	var _mediaWasPlaying:Bool = false;
	#if android
	static var _iconForIndex:Int = -1;
	static var _lastPlayMode:Int = -1;
	#end

	function updateMediaCard(elapsed:Float):Void
	{
		var sessionActive:Bool = player.playingMusic;
		#if android
		// 原生后端：封面路径完全由 Java 引擎在切歌时从列表候选挑取并写入，
		// Haxe 不能再碰（后台 curSelected 是旧的，会覆盖成错误封面）。
		if (nativePreviewActive)
		{
			// X 关闭通知：原生分支提前 return 前必须先处理 stop 请求，
			// 否则游戏内卡在试听暂停态、只能手动按 B 退出。
			if (mobile.backend.MobileUtil.isFreeplayStopRequested())
			{
				mobile.backend.MobileUtil.clearFreeplayStopRequest();
				if (player.playingMusic) stopPreviewFully();
				return;
			}
			updateNativePreviewCard(elapsed, sessionActive);
			return;
		}
		// 普通 Haxe 试听：封面由前台按选中曲目解析推送
		if (sessionActive && curSelected != _iconForIndex && curSelected >= 0 && curSelected < songs.length)
		{
			// 只有成功写入图标路径才记为已更新；失败则下一帧重试，避免图标永久缺失
			if (backend.FreeplayMediaController.updateIcon(songs[curSelected].songCharacter, songs[curSelected].folder))
				_iconForIndex = curSelected;
		}
		if (!sessionActive && _iconForIndex != -1)
		{
			_iconForIndex = -1;
			backend.FreeplayMediaController.clearIcon();
		}
		#end

		// ---- 原 Haxe 试听：媒体卡片逻辑 ----
		#if android
		// 通知里切换播放模式后，同步当前音乐的 loop（单曲=loop，其余=播完切歌）
		var curMode:Int = mobile.backend.MobileUtil.getFreeplayPlayMode();
		if (curMode != _lastPlayMode)
		{
			_lastPlayMode = curMode;
			if (sessionActive && FlxG.sound.music != null)
				FlxG.sound.music.looped = (curMode == 0);
		}
		#end
		var playing:Bool = sessionActive && FlxG.sound.music != null && FlxG.sound.music.playing;
		if (sessionActive && !_mediaWasPlaying)
			backend.FreeplayMediaController.start();
		else if (!sessionActive && _mediaWasPlaying && !mediaAutoPlay)
			backend.FreeplayMediaController.stop();
		_mediaWasPlaying = sessionActive;

		mediaStateTick += elapsed;
		if (sessionActive && mediaStateTick >= 0.2 && FlxG.sound.music != null)
		{
			mediaStateTick = 0;
			if (curSelected >= 0 && curSelected < songs.length && songs[curSelected] != null)
			{
				var title:String = songs[curSelected].songName;
				var mod:String = songs[curSelected].folder;
				backend.FreeplayMediaController.updateState(title, mod,
					FlxG.sound.music.length, FlxG.sound.music.time, playing, curSelected, songs.length);
			}
		}

		var cmd:String = backend.FreeplayMediaController.consumeCommand();
		if (cmd == 'none') return;
		if (cmd == 'stop')
		{
			// 通知 X 关闭：彻底停止试听（声音+通知+恢复菜单音乐）
			if (player.playingMusic) stopPreviewFully();
		}
		else if (cmd == 'toggle' || cmd == 'play' || cmd == 'pause')
		{
			if (player.playingMusic) player.pauseOrResume(cmd != 'pause');
		}
		else if ((cmd == 'next' || cmd == 'prev') && songs.length > 1)
		{
			stopPreviewForMediaNav();
			changeSelection((cmd == 'next') ? 1 : -1);
			mediaAutoPlay = true;
		}
		else if (cmd.startsWith('seek|'))
		{
			// 通知栏/车机/耳机拖动的进度跳转（普通 Haxe 试听路径）
			var target:Float = Std.parseFloat(cmd.substr(5));
			if (Math.isNaN(target)) target = 0;
			if (FlxG.sound.music != null)
			{
				var len:Float = FlxG.sound.music.length;
				if (len > 0) target = FlxMath.bound(target, 0, len);
				FlxG.sound.music.time = target;
				if (vocals != null && vocals.length > target) vocals.time = target;
				if (opponentVocals != null && opponentVocals.length > target) opponentVocals.time = target;
				player.curTime = target;
				lastBeatHit = -1; // 重置 beat 检测，避免跳进后 BPM 提示错乱
			}
		}
	}

	#if android
	/** 原生试听后端：读 Java 进度驱动插值时钟 + 写媒体卡片 + 消费按钮命令 */
	function updateNativePreviewCard(elapsed:Float, sessionActive:Bool):Void
	{
		var st = backend.NativePreviewController.readState();
		if (st != null)
		{
			// 用 Java 回写的进度重置本地插值基准
			nativePosEstimate = st.pos;
			nativePosStamp = haxe.Timer.stamp();
			nativePlayingEstimate = st.playing;
		}

		// 本地时间推进，保持 BPM/进度条平滑（Java 每 100ms 回写一次）
		if (nativePlayingEstimate && st != null)
			nativePosEstimate += elapsed * 1000 * st.rate;

		// 媒体卡片按钮/进度已全部由 Java 引擎自治（卡片直接读引擎写的文件），
		// Haxe 不再写 media_state、也不再消费按钮命令。

		// 回前台同步：若 Java 引擎在后台切了歌，同步游戏内选中项
		var newIdx:Int = backend.NativePreviewController.pollIndexChange();
		if (newIdx >= 0 && newIdx < songs.length && newIdx != curSelected)
		{
			curSelected = newIdx;
			instPlaying = curSelected;
			updateVisibleItems();
			Mods.currentModDirectory = songs[curSelected].folder;
		}
	}

	/** 原生后端切歌前的清理：停 Java 引擎、不碰 Haxe 音频 */
	function stopNativePreview():Void
	{
		backend.NativePreviewController.stop();
		backend.FreeplayMediaController.stop();
		nativePreviewActive = false;
		instPlaying = -1;
		player.playingMusic = false;
		player.switchPlayMusic();
		Conductor.songPosition = 0;
		lastBeatHit = -1;
		_mediaWasPlaying = false;
	}
	#end

	/** 媒体卡片切歌前的试听清理（与 BACK 停止试听一致，但不恢复菜单音乐） */
	function stopPreviewForMediaNav():Void
	{
		FlxG.sound.music.stop();
		clearPreviewSounds();
		destroyFreeplayVocals();
		FlxG.sound.music.volume = 0;
		instPlaying = -1;
		player.playingMusic = false;
		player.switchPlayMusic();
		Conductor.songPosition = 0;
		lastBeatHit = -1;
		_mediaWasPlaying = false; // 避免下一帧误判为"试听结束"而停掉媒体服务
	}

	/** 彻底停止试听（ESC / 通知 X 关闭共用）：停音频、停媒体服务、恢复菜单音乐 */
	function stopPreviewFully():Void
	{
		#if android
		if (nativePreviewActive) stopNativePreview();
		#end
		FlxG.sound.music.stop();
		backend.FreeplayMediaController.stop();
		_mediaWasPlaying = false;
		clearPreviewSounds();
		destroyFreeplayVocals();
		FlxG.sound.music.volume = 0;
		instPlaying = -1;
		player.playingMusic = false;
		player.switchPlayMusic();

		Conductor.songPosition = 0;
		lastBeatHit = -1;

		bpmText.alpha = 0;
		bpmTextBG.alpha = 0;
		bpmDisplayTime = -1;
		lastBPM = -1;
		lastBpmRampEnd = null;
		lastInRamp = false;
		bpmRampFlashTime = -1;

		FlxG.sound.playMusic(Paths.menuMusicAudio(), 0);
		FlxTween.tween(FlxG.sound.music, {volume: 1}, 1);
	}

	function changeSelection(change:Int = 0, playSound:Bool = true)
	{
		if (player.playingMusic)
			return;
		if (songs.length == 0)
			return;

		curSelected = FlxMath.wrap(curSelected + change, 0, songs.length - 1);
		_updateSongLastDifficulty();
		if (playSound)
			FlxG.sound.play(Paths.sound('scrollMenu'), 0.4);

		var newColor:Int = songs[curSelected].color;
		if (newColor != intendedColor)
		{
			intendedColor = newColor;
			FlxTween.cancelTweensOf(bg);
			FlxTween.color(bg, 1, bg.color, intendedColor);
		}

		// 只在切换歌曲时更新可见对象，而不是每帧更新
		updateVisibleItems();

		Mods.currentModDirectory = songs[curSelected].folder;
		PlayState.storyWeek = songs[curSelected].week;
		Difficulty.loadFromWeek();

		#if FEATURE_FILESYSTEM
		// 切到新曲目（可能属于不同模组）后重建该模组目录下的回放索引，
		// 否则 E 键/底部提示会一直用进入 Freeplay 时旧模组的索引，导致不显示。
		preloadReplayIndex();
		#end

		var savedDiff:String = songs[curSelected].lastDifficulty;
		var lastDiff:Int = Difficulty.list.indexOf(lastDifficultyName);
		if (savedDiff != null && !Difficulty.list.contains(savedDiff) && Difficulty.list.contains(savedDiff))
			curDifficulty = Math.round(Math.max(0, Difficulty.list.indexOf(savedDiff)));
		else if (lastDiff > -1)
			curDifficulty = lastDiff;
		else if (Difficulty.list.contains(Difficulty.getDefault()))
			curDifficulty = Math.round(Math.max(0, Difficulty.defaultList.indexOf(Difficulty.getDefault())));
		else
			curDifficulty = 0;

		changeDiff();
		_updateSongLastDifficulty();
		updateReplayBottomText(true); // 强制更新，确保切换时立即刷新回放文本
		lastLerpSelected = -9999; // 重置，确保切换歌曲时立即更新可见范围
	}

	inline private function _updateSongLastDifficulty()
		songs[curSelected].lastDifficulty = Difficulty.getString(curDifficulty, false);

	/**
	 * Get difficulty name from chart file path or meta data
	 * @param chartPath Chart file path, e.g. ".../song-hard.json"
	 * @param meta Replay meta data containing difficulty information
	 * @return Difficulty name (e.g. Easy/Normal/Hard) or default difficulty
	 */
	private function getDifficultyFromChartPath(chartPath:String, ?meta:Dynamic):Null<String>
	{
		if (meta != null && Reflect.hasField(meta, 'difficulty'))
			return Reflect.field(meta, 'difficulty');
		if (chartPath == null)
			return Difficulty.getDefault();
		// Find the last path separator
		var lastSep = chartPath.lastIndexOf('/');
		if (lastSep == -1)
			lastSep = chartPath.lastIndexOf('\\');
		var fileName:String = (lastSep >= 0) ? chartPath.substr(lastSep + 1) : chartPath;
		// Remove .json extension
		if (fileName.endsWith('.json'))
			fileName = fileName.substr(0, fileName.length - 5);
		// Find the last dash separator like "song-hard.json"
		var lastDash = fileName.lastIndexOf('-');
		if (lastDash == -1)
		{
			// No dash found, file might be "song.json" without difficulty
			return Difficulty.getDefault();
		}
		var potentialDiff:String = fileName.substr(lastDash + 1);
		// Check if the extracted part matches any difficulty name
		for (diff in Difficulty.list)
		{
			if (Paths.formatToSongPath(diff) == Paths.formatToSongPath(potentialDiff))
				return diff;
		}
		// No matching difficulty found, return default
		return Difficulty.getDefault();
	}

	#if FEATURE_FILESYSTEM
	/**
	 * 预加载回放文件索引到内存缓存中
	 * 只扫描一次文件列表，避免重复的文件I/O操作
	 */
	private function preloadReplayIndex():Void
	{
		var moddirCheck:String = (Mods.currentModDirectory != null && Mods.currentModDirectory.length > 0) ? Mods.currentModDirectory : 'global';
		// 同一模组目录下的回放列表不会变化：滚动选歌时直接复用已有索引，
		// 避免每换一首歌就重新 readDirectory + 解析全部回放 JSON（大量临时字符串 → GC 抖动）。
		if (_replayIndexMod == moddirCheck)
			return;
		_replayIndexMod = moddirCheck;

		// 跨模组来回滚动时，同一模组的索引只建立一次，之后直接复用（会话级缓存，退出 Freeplay 时清空）
		var cachedIndex:Map<String, Array<String>> = _replayIndexByMod.get(moddirCheck);
		if (cachedIndex != null)
		{
			cachedReplayIndex = cachedIndex;
			return;
		}

		// 清空之前的缓存
		cachedReplayIndex = new Map();
		_replayIndexByMod.set(moddirCheck, cachedReplayIndex);

		var replayFolderCheck:String = Paths.mods(moddirCheck + '/replay');
		if (ClientPrefs.data.modPathCompat)
		{
			var resolvedDir:String = Paths.resolveModPath(replayFolderCheck);
			if (resolvedDir != null) replayFolderCheck = resolvedDir;
		}
		
		if (!FileSystem.exists(replayFolderCheck))
		{
			// 回放文件夹不存在，直接返回
			return;
		}
		
		var files:Array<String> = FileSystem.readDirectory(replayFolderCheck);
		if (files == null || files.length == 0)
		{
			// 没有回放文件
			return;
		}
		
		// 遍历所有回放文件，建立索引
		for (f in files)
		{
			if (!f.endsWith('.replay.json'))
				continue;
			
			var p = replayFolderCheck + '/' + f;
			try
			{
				var content:String = File.getContent(p);
				var obj:Dynamic = Json.parse(content);
				var meta:Dynamic = Reflect.field(obj, 'meta');
				
				if (meta != null && Reflect.hasField(meta, 'song'))
				{
					var replaySongName:String = Reflect.field(meta, 'song');
					var formattedSongName:String = Paths.formatToSongPath(replaySongName);
					var chartPath:Dynamic = (meta != null && Reflect.hasField(meta, 'chartPath')) ? Reflect.field(meta, 'chartPath') : null;
					var replayDifficulty:String = getDifficultyFromChartPath(chartPath, meta);
					
					// 将难度添加到对应歌曲的列表中
					if (!cachedReplayIndex.exists(formattedSongName))
					{
						cachedReplayIndex.set(formattedSongName, []);
					}
					
					var difficultyList:Array<String> = cachedReplayIndex.get(formattedSongName);
					if (difficultyList.indexOf(replayDifficulty) == -1)
					{
						difficultyList.push(replayDifficulty);
					}
				}
			}
			catch (e:Dynamic)
			{
				trace('Failed to preload replay file ${f}: ' + e);
			}
		}
	}
	#end

	private function updateReplayBottomText(?forceUpdate:Bool = false):Void
	{
		if (songs.length == 0)
			return;
	#if FEATURE_FILESYSTEM
	// 仅在切换曲目/难度（forceUpdate）或进入时刷新提示文本；不再每帧/每0.5秒轮询文件系统。
	// FileSystem.exists/stat 在 Android 上会引入周期性微卡顿，而回放索引已在 create() 时预加载，
	// 后续只要基于内存中的缓存索引生成文本即可。
	if (!forceUpdate)
		return;

	// 使用预加载的索引，不再扫描文件系统
		var currentSongName:String = Paths.formatToSongPath(songs[curSelected].songName);
		var currentDifficultyName:String = Difficulty.getString(curDifficulty, false);
		
		var difficultyList:Array<String> = cachedReplayIndex.exists(currentSongName) ? cachedReplayIndex.get(currentSongName) : null;
		var songReplayCount:Int = (difficultyList != null) ? difficultyList.length : 0;
		var matchedReplayCount:Int = (difficultyList != null && difficultyList.indexOf(currentDifficultyName) != -1) ? 1 : 0;

		// 右上角 E 键回放按钮：当前曲目+难度有回放文件时显示
		if (replayButton != null)
			replayButton.visible = matchedReplayCount > 0;
		
		// Generate hint text based on index data
		if (songReplayCount > 0)
		{
			if (matchedReplayCount > 0)
			{
				// Current difficulty has matching replays
				#if !desktop
				cachedReplayText = bottomString + '\n' + Language.get('freeplay_replay_hint_mobile', [Std.string(songReplayCount)]);
				#else
				cachedReplayText = bottomString + '\n' + Language.get('freeplay_replay_hint_desktop', [Std.string(songReplayCount)]);
				#end
			}
			else
			{
				// Song has replays but current difficulty doesn't
				cachedReplayText = bottomString + '\n'
					+ Language.get('freeplay_replay_hint_nodiff', [Std.string(songReplayCount), currentDifficultyName]);
			}
		}
		else
		{
			// Current song has no replay files
			cachedReplayText = bottomString;
		}
		
		bottomText.text = cachedReplayText;
		
		// Adjust position based on text height to prevent overflow
		bottomText.y = FlxG.height - bottomText.height - 2;
		bottomBG.y = bottomText.y - 4;
		// 只有尺寸真的变了才重建位图：原实现每切一首歌都新建一张全屏宽纹理，
		// 快速滚动时会产生大量瞬时 GPU/内存分配（也是滚动卡顿的来源之一）。
		var bottomBGHeight:Int = Std.int(bottomText.height) + 8;
		if (bottomBG.frameWidth != FlxG.width || bottomBG.frameHeight != bottomBGHeight)
			bottomBG.makeGraphic(FlxG.width, bottomBGHeight, 0x99000000);
		#end
	}

	

	private function positionHighscore()
	{
		// 高分面板固定在右上角，与第一行 Tab 顶部对齐
		var topY:Float = TAB_ROW_Y;
		scoreText.y = topY;
		modText.y = scoreText.y + scoreText.height + 2;
		diffText.y = modText.y + modText.height + 2;

		scoreText.x = FlxG.width - scoreText.width - 6;
		// 面板左边界即背景底色左边缘，Tab 行按它避让
		highscoreLeft = scoreText.x - 6;

		// 背景按三行文本的实际尺寸重新缩放；updateHitbox 后 x/y 即左上角，直接对齐面板左边界
		var bgTop:Float = scoreText.y - 6;
		var bgH:Float = diffText.y + diffText.height + 4 - bgTop;
		scoreBG.scale.set((FlxG.width - highscoreLeft) / scoreBG.frameWidth, bgH / scoreBG.frameHeight);
		scoreBG.updateHitbox();
		scoreBG.x = highscoreLeft;
		scoreBG.y = bgTop;
		diffText.x = Std.int(scoreBG.x + (scoreBG.width / 2));
		diffText.x -= diffText.width / 2;
		modText.x = Std.int(scoreBG.x + (scoreBG.width / 2));
		modText.x -= modText.width / 2;

		layoutTopBar();
	}

	private function updateModText():Void
	{
		// 直接读当前选中曲目在歌单里记录的 folder，避免被全局 Mods.currentModDirectory
		// 的临时切换污染（图标预热等会临时改全局目录）。若为 '' 则视为原版。
		var modDir:String = (curSelected >= 0 && curSelected < songs.length) ? songs[curSelected].folder : '';
		var newName:String = (modDir != null && modDir.length > 0) ? modDir : 'Friday Night Funkin\'';
		var display:String = '◆ ' + newName + ' ◆';
		if (modText.text != display)
		{
			modText.text = display;
			// 文本变化导致宽度变化，重新按背景框居中
			modText.x = Std.int(scoreBG.x + (scoreBG.width / 2)) - Std.int(modText.width / 2);
		}
	}

	var _drawDistance:Int = 4;
	var _lastVisibles:Array<Int> = [];
	var _lastIconVisibles:Array<Int> = []; // 上一帧显示过的小图标索引，用于隐藏
	private var lastLerpSelected:Float = -9999; // 用于检测lerpSelected是否变化

	public function updateTexts(elapsed:Float = 0.0)
	{
		// 每帧更新lerp位置
		lerpSelected = FlxMath.lerp(curSelected, lerpSelected, Math.exp(-elapsed * 9.6));
		
		// updateVisibleItems 每帧都会刷新可见窗口（含对象位置），
		// 因此无需再用 lerpChanged 区分“重建”与“仅更新位置”两条分支。
		updateVisibleItems();
	}

	private function updateVisibleItems():Void
	{
		// 隐藏上一帧可见的文本对象（未构建的条目在 songTextArray 中为 null，跳过）
		for (i in _lastVisibles)
		{
			if (songTextArray[i] != null)
				songTextArray[i].visible = songTextArray[i].active = false;
		}
		_lastVisibles.resize(0);

		// 计算当前可见文本范围（基于lerpSelected而不是curSelected，使过渡更平滑）
		var min:Int = Math.round(Math.max(0, Math.min(songs.length, lerpSelected - _drawDistance)));
		var max:Int = Math.round(Math.max(0, Math.min(songs.length, lerpSelected + _drawDistance)));

		// 选中行优先按需创建：整页跳转时保证焦点那一行一定是完整的
		if (curSelected >= min && curSelected < max && songTextArray[curSelected] == null && ensureSongText(curSelected) != null)
			_frameTextCreated++;

		// 只显示可见范围内的文本对象；未创建的按需创建（每帧有上限，避免整页跳转时一次性建太多行卡顿）
		for (i in min...max)
		{
			var item:Alphabet = songTextArray[i];
			if (item == null)
			{
				if (_frameTextCreated >= TEXT_CREATE_PER_FRAME)
					continue;
				item = ensureSongText(i);
				_frameTextCreated++;
				if (item == null)
					continue;
			}
			item.visible = item.active = true;
			item.x = ((item.targetY - lerpSelected) * item.distancePerItem.x) + item.startPosition.x;
			item.y = ((item.targetY - lerpSelected) * 1.3 * item.distancePerItem.y) + item.startPosition.y;
			item.alpha = ((i == curSelected) ? 1.0 : 0.6) * listFade; // 选中项不透明，未选中半透明；listFade 处理切区淡入
			_lastVisibles.push(i);
		}

		// 小图标显示：独立于文本可视窗口，显示 curSelected 附近 ±ICON_RADIUS 的图标。
		// 位置用与文本相同的投影公式手动计算（不再依赖 sprTracker），
		// 这样即使文本行未渲染，附近小图标也能正确显示，避免“只有选中项才显示图标”的问题。
		hideLastIcons();
		var iconMin:Int = Math.round(Math.max(0, Math.min(songs.length, lerpSelected - ICON_RADIUS)));
		var iconMax:Int = Math.round(Math.max(0, Math.min(songs.length, lerpSelected + ICON_RADIUS)));
		for (i in iconMin...iconMax)
		{
			var songItem:Alphabet = songTextArray[i];
			if (songItem == null)
				continue; // 文本行尚未创建，图标位置依赖其尺寸，下一帧会随文本补建

			var icon:HealthIcon = iconArray[i];
			if (icon == null)
			{
				// 按需创建（每帧有上限，把 PNG 解码/文件系统探测摊到多帧）
				if (iconLoadStatus[i] || _frameIconCreated >= ICON_WARM_PER_FRAME)
					continue;
				icon = ensureIcon(i);
				_frameIconCreated++;
				if (icon == null)
					continue;
			}

			// 与 HealthIcon.update 中跟随 sprTracker 的偏移一致：(sprTracker.x + width + 12, sprTracker.y - 30)
			var sx:Float = ((songItem.targetY - lerpSelected) * songItem.distancePerItem.x) + songItem.startPosition.x;
			var sy:Float = ((songItem.targetY - lerpSelected) * 1.3 * songItem.distancePerItem.y) + songItem.startPosition.y;
			icon.setPosition(sx + songItem.width + 12, sy - 30);
			icon.visible = icon.active = true;
			icon.alpha = ((i == curSelected) ? 1.0 : 0.6) * listFade; // 设置选中项的透明度；listFade 处理切区淡入
			_lastIconVisibles.push(i);
		}

		// 远距离回收，让内存不随浏览时长/曲库规模无限增长
		recycleDistantItems();
	}

	// 隐藏上一帧显示过的小图标（含超出文本可视窗口的邻近图标）
	private function hideLastIcons():Void
	{
		for (i in _lastIconVisibles)
		{
			if (iconArray[i] != null)
				iconArray[i].visible = iconArray[i].active = false;
		}
		_lastIconVisibles.resize(0);
	}

	/**
	 * 复用同一张底图仅做缩放来适配 BPM 文本尺寸，避免在 BPM 变化时反复
	 * 新建 BitmapData（FlxGraphic.fromRectangle）造成不定时 GC 尖刺。
	 */
	private function refreshBpmBackground():Void
	{
		bpmTextBG.setGraphicSize(Std.int(bpmText.width + 20), Std.int(bpmText.height + 10));
		bpmTextBG.updateHitbox();
		bpmTextBG.x = bpmText.x - 10;
		bpmTextBG.y = bpmText.y - 5;
	}

	/**
	 * 把评分百分比格式化为固定 2 位小数的字符串，避免每帧使用
	 * split('.') + while 循环拼接产生的临时字符串数组（GC 来源）。
	 *
	 * 输入兼容两种格式：
	 *   - 0~1   (ratingPercent 原生格式，如 0.955 = 95.5%)
	 *   - 0~100 (旧 saveScore 中 ratingPercent * 100 的格式)
	 * 自动检测：r > 1.0 视为 0~100，反之为 0~1。
	 */
	private function buildRatingString(r:Float):String
	{
		if (r > 1.0) r = r / 100;

		var v:Int = Std.int(Math.round(r * 10000));
		var dec:Int = v % 100;
		if (dec < 0) dec = -dec;
		var intPart:Int = Std.int(v / 100);
		return intPart + '.' + (dec < 10 ? '0' + dec : '' + dec);
	}

	private var lastSectionHit:Int = -1;

	override function stepHit():Void
	{
		super.stepHit();

		// 每section（章节）触发背景缩放动画（不再是每4步）
		if (lastSectionHit != curSection && player.playingMusic)
		{
			lastSectionHit = curSection;
			sectionHit();
		}
	}

	private var lastBeatHit:Int = -1;
	private var iconScaleLerp:Float = 0; // 图标缩放Lerp进度 (0-1)
	private var iconBeatElapsed:Float = 0; // 图标节拍动画已过去时间
	private var iconBeatDuration:Float = 0; // 图标节拍动画总时长

	override function beatHit():Void
	{
		// trace('beatHit called, curBeat: ' + curBeat + ', lastBeatHit: ' + lastBeatHit + ', playingMusic: ' + player.playingMusic);
		if (lastBeatHit >= curBeat || !player.playingMusic)
		{
			// trace('beatHit blocked: lastBeatHit >= curBeat = ' + (lastBeatHit >= curBeat) + ', !playingMusic = ' + (!player.playingMusic));
			return;
		}

		lastBeatHit = curBeat;

		// 选中图标立刻缩放到1.1，然后开始lerp回1
		if (iconArray != null && iconArray[curSelected] != null)
		{
			var icon:HealthIcon = iconArray[curSelected];
			icon.scale.set(1.1, 1.1);
			iconBeatElapsed = 0;
			iconBeatDuration = Conductor.crochet / 1000;
		}
	}

	override function sectionHit():Void
	{
		// 背景每section缩放一次（每section触发一次）
		// 不再调用super.sectionHit()，避免父类中的额外缩放
		// 只有当缩放接近完成时才重新触发，避免在lerp动画中重复设置
		if (bg != null && player.playingMusic && bg.scale.x <= 1.01)
		{
			bg.scale.set(1.05, 1.05);
			bgBeatElapsed = 0;
			bgBeatDuration = Conductor.crochet / 1000;
		}
	}

	private function buildChartInfo(songData:SwagSong):Void
	{
		if (songData == null)
			return;

		var songName:String = songData.song;
		var bpm:Float = songData.bpm;
		var speed:Float = songData.speed;
		var fmt:String = songData.format;
		var p1:String = songData.player1;
		var p2:String = songData.player2;
		var sections:Array<SwagSection> = songData.notes;
		var secCount:Int = (sections != null) ? sections.length : 0;

		var totalNotes:Int = 0;
		var totalEvents:Int = (songData.events != null) ? songData.events.length : 0;
		if (sections != null)
		{
			for (sec in sections)
			{
				if (sec.sectionNotes != null)
					totalNotes += sec.sectionNotes.length;
			}
		}

		var lastTime:Float = 0;
		if (sections != null && sections.length > 0)
		{
			var lastSec:SwagSection = sections[sections.length - 1];
			var secBeats:Float = 4;
			var lastBeats:Null<Float> = cast lastSec.sectionBeats;
			if (lastBeats != null && !Math.isNaN(lastBeats))
				secBeats = lastBeats;

			var baseTime:Float = 0;
			for (i in 0...sections.length - 1)
			{
				var sb:Float = 4;
				var rawBeats:Null<Float> = cast sections[i].sectionBeats;
				if (rawBeats != null && !Math.isNaN(rawBeats))
					sb = rawBeats;
				baseTime += (sb * 60000) / bpm;
			}
			lastTime = baseTime + (secBeats * 60000) / bpm;
			var lastNoteTime:Float = 0;
			if (lastSec.sectionNotes != null)
			{
				for (note in lastSec.sectionNotes)
				{
					var nt:Float = note[0];
					if (nt > lastNoteTime)
						lastNoteTime = nt;
				}
				if (lastNoteTime > 0)
					lastTime = lastNoteTime + (secBeats * 60000) / bpm;
			}
		}

		var durationStr:String = '';
		if (lastTime > 0)
		{
			var totalSec:Float = lastTime / 1000;
			var mins:Int = Std.int(totalSec / 60);
			var secs:Int = Std.int(totalSec % 60);
			var ms:Int = Std.int(lastTime % 1000);
			durationStr = '$mins:${StringTools.lpad(Std.string(secs), '0', 2)}.${StringTools.lpad(Std.string(ms), '0', 3)}';
		}
		else
		{
			durationStr = 'N/A';
		}

		var lines:Array<String> = [];
		lines.push(Language.get('chartinfo_song', [songName]));
		lines.push(Language.get('chartinfo_bpm', [Std.string(Math.round(bpm))]));
		lines.push(Language.get('chartinfo_speed', [Std.string(speed)]));
		lines.push(Language.get('chartinfo_format', [fmt]));

		// 键数信息行：紧跟 format 行。统一用 Keys 标签（与值语义一致，不再把键数标成 Mania）；
		// 有 mania 字段时括号附原始 0-based 档位，方便对照谱面 JSON。
		// 若原始 mania 声明与实际音符布局明显不符，追加一行红色警告（applyMarkup 标记）。
		var audit:KeyAuditSnapshot = songData.keyAudit;
		var playerKeys:Int = Song.getPlayerKeys(songData);
		var opponentKeys:Int = Song.getOpponentKeys(songData);
		if (Song.isDualChart(songData))
			lines.push(Language.get('chartinfo_keys_dual', [Std.string(playerKeys), Std.string(opponentKeys)]));
		else if (audit != null && audit.hasManiaField)
			lines.push(Language.get('chartinfo_keys_mania', [Std.string(playerKeys), Std.string(audit.rawMania)]));
		else
			lines.push(Language.get('chartinfo_keys', [Std.string(playerKeys)]));

		if (audit != null && audit.declaredMismatch)
		{
			// §...§ 为红色标记，与暂停界面单行多色同理。
			// 不列 noteMaxCol——psych_v1 是双轨编码，0-7 列其实是 4K，列号容易被误读成键数。
			lines.push('§' + Language.get('chartinfo_keys_mismatch', [
				Std.string(audit.rawMania),
				Std.string(playerKeys)
			]) + '§');
		}

		lines.push(Language.get('chartinfo_sections', [Std.string(secCount)]));
		lines.push(Language.get('chartinfo_notes', [Std.string(totalNotes)]));
		lines.push(Language.get('chartinfo_events', [Std.string(totalEvents)]));
		lines.push(Language.get('chartinfo_duration', [durationStr]));
		lines.push(Language.get('chartinfo_players', [p1, p2]));
		if (songData.stage != null && songData.stage.length > 0)
			lines.push(Language.get('chartinfo_stage', [songData.stage]));
		if (songData.generatedBy != null && songData.generatedBy.length > 0)
			lines.push(Language.get('chartinfo_by', [songData.generatedBy]));

		var infoText:String = lines.join('\n');
		chartInfoText.clearFormats(); // 清掉上一次 applyMarkup 的残留格式
		chartInfoText.text = infoText;
		// 单行多色：§...§ 包裹的片段显示为红色（键数声明不一致警告）。
		// 与 PauseSubState 的 applyMarkup 原理一致，marker 本身不会显示出来。
		chartInfoText.applyMarkup(infoText, [
			new FlxTextFormatMarkerPair(new FlxTextFormat(0xFFFF4040), '§')
		]);

		var textH:Float = chartInfoText.height;
		// 标题 24px + 间距 8 + 上下留白，动态撑高
		var newH:Float = Std.int(textH + 48);
		var infoPanelX:Float = FlxG.width - 280 - 12;
		var infoPanelY:Float = (FlxG.height - newH) / 2;

		chartInfoBG.setGraphicSize(280, newH);
		chartInfoBG.updateHitbox();
		chartInfoBG.x = infoPanelX;
		chartInfoBG.y = infoPanelY;
		chartInfoTitle.x = infoPanelX + 8;
		chartInfoTitle.y = infoPanelY + 6;
		chartInfoText.x = infoPanelX + 8;
		chartInfoText.y = infoPanelY + 32;

		_chartInfoBuilt = true;
	}

	override function destroy():Void
	{
		// 清理转谱提示的排队状态，避免残留到下次进入 Freeplay
		convertingPending = false;
		pendingSongLower = null;
		pendingPoop = null;

		// 清理背景缩放状态
		bgScaleLerp = 0;
		bgBeatElapsed = 0;
		bgBeatDuration = 0;

		// 重置Freeplay播放标志
		isFreeplayPlayingMusic = false;

		// 分区变动落盘（切区时只改了内存）
		if (categoryPrefsDirty)
		{
			categoryPrefsDirty = false;
			ClientPrefs.saveSettings();
		}

		// 离开 Freeplay 时恢复 FPS 计数器（是否显示仍由 showFPS 设置决定）
		Main.forceHideFPS = false;
		Main.updateFPSCounterVisibility();

		// 清理谱面缓存，释放内存
		_songDataCache.clear();
		_songPathCache.clear();
		_audioModCache.clear();
		_songCacheLRU = [];
		_replayIndexByMod.clear();
		_iconTexRefs = new Map();
		_iconTexLRU = [];
		#if (sys && FEATURE_FILESYSTEM)
		// 停止后台预解析工作线程并清空队列，避免线程泄漏
		_prefetchWorkerRunning = false;
		_prefetchWorker = null;
		_prefetchQueueMutex.acquire();
		_prefetchQueue = new Array();
		_prefetchQueueMutex.release();
		_prefetchMutex.acquire();
		_prefetchDone.clear();
		_prefetchMutex.release();
		_prefetchBusy.clear();
		_prefetchFailed.clear();
		#end

		// 离开 Freeplay 时释放残余的试听音频缓存（防止之前未来得及释放的累积）
		clearPreviewSounds();

		// 释放两行分区 Tab 栏的卡片精灵
		if (categoryEditor != null)
		{
			categoryEditor.destroy();
			categoryEditor = null;
		}
		if (fixedTabBar != null)
		{
			fixedTabBar.destroy();
			fixedTabBar = null;
		}
		if (customTabBar != null)
		{
			customTabBar.destroy();
			customTabBar = null;
		}
		if (categoryEditButton != null)
		{
			categoryEditButton.destroy();
			categoryEditButton = null;
		}

		// 兜底：离开界面时停掉媒体卡片/原生引擎（正常停止试听也会调，这里防止遗漏）
		#if android
		if (nativePreviewActive) backend.NativePreviewController.stop();
		#end
		backend.FreeplayMediaController.stop();

		// --- 资源彻底释放 ---
		// 1. 清除 'freeplay' tag 保护（HealthIcon 图标才能被 clearStoredMemory 回收）
		HealthIcon._excludeContext = null;
		Paths.clearExcludedByTag('freeplay');
		// 2. 再释放本状态不再需要的静态缓存（下次进 Freeplay 会重新构建）
		#if MODS_ALLOWED
		WeekData._invalidateReloadCache();
		#end
		Mods.invalidateDirectoriesCache(); // 顺带清 globalModsExistsCache + Paths._atlasCache
		// 3. 现在 clearStoredMemory / clearUnusedMemory 才能真正回收所有 freeplay 资源
		super.destroy();
		Paths.clearStoredMemory();
		Paths.clearUnusedMemory();

		FlxG.autoPause = ClientPrefs.data.autoPause;
		if (!FlxG.sound.music.playing && !stopMusicPlay)
			FlxG.sound.playMusic(Paths.menuMusicAudio());

		// 清理BPM提示
		bpmText = null;
		bpmTextBG = null;

		// 清理谱面信息面板
		chartInfoBG = null;
		chartInfoTitle = null;
		chartInfoText = null;
		_chartInfoBuilt = false;
		_chartInfoVisible = true;
	}
}

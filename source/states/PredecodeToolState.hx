package states;

import flixel.FlxG;
import flixel.FlxSprite;
import flixel.FlxState;
import flixel.text.FlxText;
import flixel.util.FlxColor;
import flixel.math.FlxMath;
import backend.PredecodeCache;

#if sys
import sys.thread.Thread;
import sys.thread.Mutex;
import sys.io.File;
import sys.FileSystem;
import lime.graphics.Image;
import lime.utils.UInt8Array;
#end

/**
 * 游戏内「预解码图集」工具界面。
 *
 * 让用户主动把大图预先解码成 RGBA + zlib 缓存，运行时加载跳过缓慢的 libpng。
 * 默认不启用；生成后需在设置里打开 usePredecodedCache 才会生效。
 *
 * 选择范围：基础资源 / 指定模组 / 全部。只处理超过尺寸阈值的 PNG，小图解码本就快，跳过。
 */
class PredecodeToolState extends MusicBeatState
{
	#if sys
	static inline var MIN_PIXELS:Int = 1500 * 1500; // 小于此面积的图解码通常 <80ms，不值得缓存

	var statusText:FlxText;
	var progressText:FlxText;
	var hintText:FlxText;
	var bar:FlxSprite;
	var barBg:FlxSprite;

	// 任务队列
	var jobs:Array<{key:String, file:String}> = [];
	var jobMutex:Mutex = new Mutex();
	var workerThread:Thread = null;
	var workerRunning:Bool = false;

	// 进度（worker 写，主线程读）
	var progressMutex:Mutex = new Mutex();
	var doneCount:Int = 0;
	var totalCount:Int = 0;
	var successCount:Int = 0;
	var lastJob:String = '';
	var finished:Bool = false;

	var started:Bool = false;
	#end

	override function create()
	{
		var bg:FlxSprite = new FlxSprite().makeGraphic(FlxG.width, FlxG.height, FlxColor.fromRGB(18, 18, 28));
		add(bg);

		var title:FlxText = new FlxText(0, 60, FlxG.width, 'Atlas predecode tool', 36);
		title.setFormat(Paths.font('vcr.ttf'), 36, FlxColor.WHITE, CENTER);
		add(title);

		#if sys
		var st = PredecodeCache.stats();
		var info:FlxText = new FlxText(0, 130, FlxG.width,
			'Cache: ${st.count} files, ' + Math.round(st.bytes / 1048576) + ' MB', 20);
		info.setFormat(Paths.font('vcr.ttf'), 20, 0xFFAAAAAA, CENTER);
		add(info);

		statusText = new FlxText(0, 200, FlxG.width, getMenuText(), 22);
		statusText.setFormat(Paths.font('vcr.ttf'), 22, 0xFFB0FFC0, CENTER);
		add(statusText);

		progressText = new FlxText(0, 300, FlxG.width, '', 20);
		progressText.setFormat(Paths.font('vcr.ttf'), 20, FlxColor.WHITE, CENTER);
		add(progressText);

		barBg = new FlxSprite().makeGraphic(FlxG.width - 200, 24, FlxColor.fromRGB(50, 50, 60));
		barBg.screenCenter();
		barBg.y = 360;
		add(barBg);
		bar = new FlxSprite(barBg.x + 2, barBg.y + 2).makeGraphic(1, 1, 0xFF66CC88);
		bar.scale.set(0, 20);
		bar.updateHitbox();
		add(bar);

		hintText = new FlxText(0, FlxG.height - 120, FlxG.width,
			'LEFT/RIGHT: select   ENTER: start   C: clear cache   ESC: back\n'
			+ 'After building, enable "Use predecoded cache" in Graphics settings.', 16);
		hintText.setFormat(Paths.font('vcr.ttf'), 16, 0xFF888888, CENTER);
		add(hintText);
		#else
		var info:FlxText = new FlxText(0, 200, FlxG.width,
			'Not available on this platform (requires filesystem).', 22);
		info.setFormat(Paths.font('vcr.ttf'), 22, FlxColor.WHITE, CENTER);
		add(info);
		#end

		super.create();
	}

	#if sys
	var selectedMode:Int = 0; // 0=基础, 1..N=模组, N+1=全部
	var modeNames:Array<String> = [];

	function rebuildModes()
	{
		modeNames = ['Base game'];
		for (m in Mods.getModDirectories()) modeNames.push('Mod: ' + m);
		modeNames.push('All (base + mods)');
		if (selectedMode >= modeNames.length) selectedMode = modeNames.length - 1;
	}

	function getMenuText():String
	{
		rebuildModes();
		return '> ' + modeNames[selectedMode] + ' <  (' + (selectedMode + 1) + '/' + modeNames.length + ')';
	}
	#end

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

			progressText.text = 'Processed $d / $t   (cached $s)' + (last.length > 0 ? '\n' + last : '');
			var ratio:Float = t > 0 ? d / t : 0;
			bar.scale.x = (barBg.width - 4) * ratio;
			bar.updateHitbox();

			if (fin)
			{
				started = false;
				statusText.text = 'Done. Enable "Use predecoded cache" in Graphics settings.';
			}
			if (controls.BACK && !workerRunning)
				close();
			return;
		}

		if (controls.BACK)
		{
			close();
			return;
		}

		rebuildModes();
		if (controls.UI_LEFT_P) selectedMode = (selectedMode - 1 + modeNames.length) % modeNames.length;
		if (controls.UI_RIGHT_P) selectedMode = (selectedMode + 1) % modeNames.length;
		statusText.text = getMenuText();

		if (controls.ACCEPT)
			startBuild();
		else if (FlxG.keys.justPressed.C)
			clearCache();
		#end
	}

	#if sys
	function clearCache()
	{
		var n:Int = PredecodeCache.clearAll();
		statusText.text = 'Cleared $n cache files.';
		progressText.text = '';
	}

	function startBuild()
	{
		if (workerRunning) return;
		started = true;
		statusText.text = 'Scanning images...';
		progressText.text = '';
		bar.scale.x = 0;
		bar.updateHitbox();

		// 扫描任务放到新线程，避免卡 UI
		Thread.create(() -> {
			var found = scanJobs(selectedMode);
			jobMutex.acquire();
			jobs = found;
			jobMutex.release();
			progressMutex.acquire();
			totalCount = found.length;
			doneCount = 0;
			successCount = 0;
			lastJob = '';
			finished = false;
			progressMutex.release();

			if (found.length == 0)
			{
				progressMutex.acquire();
				finished = true;
				progressMutex.release();
				return;
			}

			// 单线程顺序处理：解码大图本身吃满内存带宽，多开反而 OOM
			workerRunning = true;
			for (job in found)
			{
				processJob(job);
				progressMutex.acquire();
				doneCount++;
				lastJob = job.key;
				progressMutex.release();
			}
			workerRunning = false;
			progressMutex.acquire();
			finished = true;
			progressMutex.release();
		});
	}

	function scanJobs(mode:Int):Array<{key:String, file:String}>
	{
		var out:Array<{key:String, file:String}> = [];
		var roots:Array<String> = [];

		var baseImages:String = Paths.getPath('images/', IMAGE);
		// Paths.getPath 给的是文件路径，这里直接构造目录
		if (mode == 0 || mode == modeNames.length - 1)
			roots.push('assets/shared/images');
		if (mode > 0)
		{
			var mods = Mods.getModDirectories();
			if (mode == modeNames.length - 1)
			{
				for (m in mods) roots.push('mods/' + m + '/images');
			}
			else if (mode - 1 < mods.length)
			{
				roots.push('mods/' + mods[mode - 1] + '/images');
			}
		}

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
			if (FileSystem.isDirectory(full))
			{
				collectPngs(root, full, out);
			}
			else if (StringTools.endsWith(name.toLowerCase(), '.png'))
			{
				// 用相对 root 的路径作缓存 key，和加载时的 requestKey 对应
				var rel:String = StringTools.replace(full.substr(root.length + 1), '\\', '/');
				var key:String = 'images/' + rel;
				// 跳过已有有效缓存的
				if (!PredecodeCache.hasValidCache(key, full))
					out.push({key: key, file: full});
			}
		}
	}

	function processJob(job:{key:String, file:String})
	{
		try
		{
			var img:Image = Image.fromFile(job.file);
			if (img == null || img.buffer == null || img.width * img.height < MIN_PIXELS)
				return;

			// 取像素字节。UInt8Array 到 Bytes 没有跨平台 cast，逐字节复制是唯一安全方式。
			// 同时把 native 的 BGRA32 交换成缓存约定的 RGBA32（一次循环完成两件事）。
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
			else
			{
				for (i in 0...total) bytes.set(i, src[i]);
			}

			if (PredecodeCache.save(job.key, job.file, buf.width, buf.height, bytes))
			{
				progressMutex.acquire();
				successCount++;
				progressMutex.release();
			}
		}
		catch (e:Dynamic)
		{
			trace('[PredecodeTool] failed ${job.file}: $e');
		}
	}
	#end

	function close()
	{
		MusicBeatState.switchState(new options.ToolsSettingsSubState());
	}
}

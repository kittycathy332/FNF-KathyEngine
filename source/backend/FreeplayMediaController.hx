package backend;

/**
 * Freeplay 试听媒体卡片控制器（仅 Android 生效，其他平台全部空实现）。
 *
 * 与游戏同进程，所有状态/控制/封面都走 MobileUtil → Java FreeplayBridge 内存桥，
 * 不落盘、不轮询文件。本控制器驱动原生媒体卡片：把曲名/模组/进度写进内存快照，
 * Java 服务轮询快照刷通知；通知按钮写进内存命令队列，这里在 update() 里消费。
 */
class FreeplayMediaController
{
	#if android
	static var active:Bool = false;
	static inline var CMD_NONE:String = 'none';
	#end

	/** 试听开始：启动服务 */
	public static function start():Void
	{
		#if android
		try
		{
			// 清掉上次 X 关闭残留的 stop 标志，避免本次刚进入就被误判退出
			mobile.backend.MobileUtil.clearFreeplayStopRequest();
			// 路径参数仅为兼容 JNI 签名，Java 侧已忽略（状态走内存桥）
			mobile.backend.MobileUtil.startFreeplayMediaService('', '');
			active = true;
		}
		catch (e:Dynamic) { trace('[FreeplayMedia] start failed: ' + e); active = false; }
		#end
	}

	/** 试听停止：停服务、清命令 */
	public static function stop():Void
	{
		#if android
		try
		{
			clearIcon();
			mobile.backend.MobileUtil.stopFreeplayMediaService();
		}
		catch (e:Dynamic) { trace('[FreeplayMedia] stop failed: ' + e); }
		active = false;
		#end
	}

	/** 写卡片状态（推内存快照） */
	public static function updateState(title:String, mod:String, durationMs:Float, positionMs:Float,
		playing:Bool, songIndex:Int, totalSongs:Int):Void
	{
		#if android
		if (!active) return;
		try
		{
			mobile.backend.MobileUtil.pushFreeplayCardState(title, mod, durationMs, positionMs, playing, songIndex, totalSongs);
		}
		catch (e:Dynamic) {}
		#end
	}

	/**
	 * 零磁盘探测地拼出图标候选绝对路径（mod 优先，shared 兜底），用 ';' 分隔。
	 * 用于进入试听时随列表一次性推给 Java：Haxe 全程不 fileExists，不卡主线程；
	 * Java 端遍历候选挑第一个存在的。这是后台切歌也能换封面的关键。
	 */
	public static function iconCandidates(char:String, folder:String):String
	{
		#if android
		var cwd:String = Sys.getCwd();
		if (cwd.length > 0 && !StringTools.endsWith(cwd, '/')) cwd += '/';
		var c:Array<String> = [];
		// mod 图标：Paths.mods 是纯字符串拼接、无磁盘探测（modPathCompat 才解析）
		if (folder != null && folder.length > 0) {
			c.push(Paths.mods(folder + '/images/icons/icon-' + char + '.png'));
			c.push(Paths.mods(folder + '/images/icons/leather/' + char + '-icons.png'));
			c.push(Paths.mods(folder + '/images/icons/os/icon-' + char + '.png'));
		}
		c.push(cwd + 'assets/shared/images/icons/icon-' + char + '.png');
		c.push(cwd + 'assets/shared/images/icons/icon-face.png');
		return c.join(';');
		#else
		return '';
		#end
	}

	/**
	 * 解析曲目图标 PNG 的绝对路径（复刻 HealthIcon.changeIcon 的路径选择）。
	 * 供 updateIcon（当前曲）使用；原生后端列表改用 iconCandidates 零探测。
	 * @return 绝对路径；失败返回 null
	 */
	public static function resolveIconAbs(char:String, folder:String):String
	{
		#if android
		var savedDir:String = Mods.currentModDirectory;
		Mods.currentModDirectory = (folder != null) ? folder : '';
		try
		{
			var name:String = 'icons/' + char;
			if (ClientPrefs.data.loadLeatherIcons == 'leather') {
				var leatherName:String = 'icons/leather/' + char + '-icons';
				if (Paths.fileExists('images/' + leatherName + '.png', IMAGE)) name = leatherName;
			} else if (ClientPrefs.data.loadLeatherIcons == 'os') {
				var osName:String = 'icons/os/icon-' + char;
				if (Paths.fileExists('images/' + osName + '.png', IMAGE)) name = osName;
			}
			if (!Paths.fileExists('images/' + name + '.png', IMAGE)) name = 'icons/icon-' + char;
			if (!Paths.fileExists('images/' + name + '.png', IMAGE)) name = 'icons/icon-face';

			var rel:String = Paths.getPath('images/' + name + '.png', IMAGE);
			var abs:String = rel;
			if (!rel.startsWith('/')) {
				var cwd:String = Sys.getCwd();
				if (cwd.length > 0 && !StringTools.endsWith(cwd, '/')) cwd += '/';
				abs = cwd + rel;
			}
			Mods.currentModDirectory = savedDir;
			return abs;
		}
		catch (e:Dynamic) {
			Mods.currentModDirectory = savedDir;
			trace('[FreeplayMedia] resolveIconAbs failed: ' + e);
			return null;
		}
		#else
		return null;
		#end
	}

	/**
	 * 更新媒体卡片封面图标：解析图标 PNG 绝对路径推给 Java（同进程直接解码，不落盘）。
	 * @return 是否成功解析并推送
	 */
	public static function updateIcon(char:String, folder:String):Bool
	{
		#if android
		try
		{
			var abs:String = resolveIconAbs(char, folder);
			if (abs == null) return false;
			// 直接推源文件路径给 Java，不复制、不落盘（同进程可读任意 Haxe 可读路径）
			mobile.backend.MobileUtil.setFreeplayIconPath(abs);
			return true;
		}
		catch (e:Dynamic) { trace('[FreeplayMedia] updateIcon failed: ' + e); }
		return false;
		#else
		return false;
		#end
	}

	/** 清空封面（停止试听时调用） */
	public static function clearIcon():Void
	{
		#if android
		try { mobile.backend.MobileUtil.clearFreeplayIcon(); } catch (e:Dynamic) {}
		#end
	}

	/**
	 * 消费一条控制命令（next/prev/toggle/play/pause/seek|毫秒），读完即出队。
	 * @return 命令字符串，无命令返回 'none'
	 */
	public static function consumeCommand():String
	{
		#if android
		if (!active) return CMD_NONE;
		try
		{
			var cmd:String = mobile.backend.MobileUtil.pollFreeplayMediaCommand();
			if (cmd == null) return CMD_NONE;
			cmd = StringTools.trim(cmd);
			var isSeek:Bool = cmd.startsWith('seek|');
			if (cmd != 'next' && cmd != 'prev' && cmd != 'toggle' && cmd != 'play' && cmd != 'pause'
				&& cmd != 'stop' && !isSeek)
				return CMD_NONE;
			return cmd;
		}
		catch (e:Dynamic) { return CMD_NONE; }
		#else
		return 'none';
		#end
	}
}

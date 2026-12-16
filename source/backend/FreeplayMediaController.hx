package backend;

#if android
import sys.io.File;
import sys.FileSystem;
#end

/**
 * Freeplay 试听媒体卡片控制器（仅 Android 生效，其他平台全部空实现）。
 *
 * 音频播放仍由 Haxe 侧负责（保留人声双轨/变速/BPM 同步），本控制器只驱动
 * 原生媒体卡片：把曲名/模组/进度写进状态文件，Java 服务轮询展示；
 * 通知按钮的命令写进控制文件，这里在 update() 里消费并回调 FreeplayState。
 */
class FreeplayMediaController
{
	#if android
	static var statePath:String = '';
	static var controlPath:String = '';
	static var active:Bool = false;
	static inline var CMD_NONE:String = 'none';
	#end

	/** 试听开始：初始化文件与服务 */
	public static function start():Void
	{
		#if android
		try
		{
			var root:String = PredecodeCache.getCacheRoot();
			statePath = root + 'freeplay_media_state.txt';
			controlPath = root + 'freeplay_media_control.txt';
			File.saveContent(controlPath, CMD_NONE);
			mobile.backend.MobileUtil.startFreeplayMediaService(statePath, controlPath);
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
			if (controlPath.length > 0) File.saveContent(controlPath, CMD_NONE);
			mobile.backend.MobileUtil.stopFreeplayMediaService();
		}
		catch (e:Dynamic) { trace('[FreeplayMedia] stop failed: ' + e); }
		active = false;
		#end
	}

	/**
	 * 写状态（每帧或节流调用）。
	 * @param title 曲名
	 * @param mod 模组名
	 * @param durationMs 总时长
	 * @param positionMs 当前位置
	 * @param playing 是否播放中
	 * @param songIndex 当前曲目索引
	 * @param totalSongs 曲目总数
	 */
	public static function updateState(title:String, mod:String, durationMs:Float, positionMs:Float,
		playing:Bool, songIndex:Int, totalSongs:Int):Void
	{
		#if android
		if (!active || statePath.length == 0) return;
		try
		{
			var cleanTitle:String = sanitize(title);
			var cleanMod:String = sanitize(mod);
			var line:String = cleanTitle + '|' + cleanMod + '|' + Std.int(durationMs) + '|'
				+ Std.int(positionMs) + '|' + (playing ? '1' : '0') + '|' + songIndex + '|' + totalSongs;
			File.saveContent(statePath, line);
		}
		catch (e:Dynamic) {}
		#end
	}

	/**
	 * 消费一条控制命令（next/prev/toggle/play/pause），读完复位。
	 * @return 命令字符串，无命令返回 'none'
	 */
	public static function consumeCommand():String
	{
		#if android
		if (!active || controlPath.length == 0) return CMD_NONE;
		try
		{
			if (!FileSystem.exists(controlPath)) return CMD_NONE;
			var cmd:String = StringTools.trim(File.getContent(controlPath));
			if (cmd != 'next' && cmd != 'prev' && cmd != 'toggle' && cmd != 'play' && cmd != 'pause')
				cmd = CMD_NONE;
			if (cmd != CMD_NONE) File.saveContent(controlPath, CMD_NONE);
			return cmd;
		}
		catch (e:Dynamic) { return CMD_NONE; }
		#else
		return 'none';
		#end
	}

	#if android
	static function sanitize(s:String):String
	{
		if (s == null) return '';
		// 状态文件用 | 分隔，换行也会破坏 readLine
		s = StringTools.replace(s, '|', '/');
		s = StringTools.replace(s, '\n', ' ');
		s = StringTools.replace(s, '\r', ' ');
		return s;
	}
	#end
}

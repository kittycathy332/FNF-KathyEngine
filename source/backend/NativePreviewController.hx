package backend;

#if android
import sys.io.File;
import sys.FileSystem;
#end

/**
 * Freeplay 原生试听后端控制器（仅 Android + 设置 nativePreviewAudio 开启时生效）。
 *
 * 音频全程由 Java MediaPlayer 播放，且后台完全自治：
 * - 启动时把整个播放列表(曲名/模组/Inst路径/人声路径)一次性写入列表文件；
 * - Java 引擎自己维护当前索引、切歌、写进度与索引；
 * - 媒体卡片按钮由 Java 直接响应，不经过 Haxe；
 * - Haxe 只在前台读进度/索引驱动 UI，回前台时同步选中项。
 */
class NativePreviewController
{
	#if android
	static var root:String = '';
	static var ctrlPath:String = '';
	static var statePath:String = '';
	static var listPath:String = '';
	static var active:Bool = false;
	static var lastSyncIndex:Int = -1;
	#end

	public static function isEnabled():Bool
	{
		#if android
		return ClientPrefs.data.nativePreviewAudio;
		#else
		return false;
		#end
	}

	/** 启动引擎并写播放列表。list: 每项 {title, mod, inst, vocal} */
	public static function start(list:Array<{title:String, mod:String, inst:String, vocal:String}>, startIndex:Int):Void
	{
		#if android
		if (!isEnabled()) return;
		try
		{
			root = PredecodeCache.getCacheRoot();
			ctrlPath = root + 'freeplay_native_ctrl.txt';
			statePath = root + 'freeplay_native_state.txt';
			listPath = root + 'freeplay_native_list.txt';

			// 写播放列表：每行 title|mod|inst|vocal
			var lines:Array<String> = [];
			for (item in list)
				lines.push(sanitize(item.title) + '|' + sanitize(item.mod) + '|' + sanitize(item.inst) + '|' + sanitize(item.vocal));
			File.saveContent(listPath, lines.join('\n'));

			File.saveContent(ctrlPath, 'stop');
			File.saveContent(statePath, '0|0|0|1|' + startIndex + '|');
			// 标志文件：媒体卡片服务据此把进度/按钮改为读原生引擎
			File.saveContent(root + 'freeplay_native_active.txt', '1');
			mobile.backend.MobileUtil.startNativeAudio(ctrlPath, statePath, listPath);
			active = true;
			lastSyncIndex = startIndex;
		}
		catch (e:Dynamic) { trace('[NativePreview] start failed: ' + e); active = false; }
		#end
	}

	public static function stop():Void
	{
		#if android
		if (!active) return;
		try
		{
			writeCtrl('stop');
			mobile.backend.MobileUtil.stopNativeAudio();
			if (root.length > 0) File.saveContent(root + 'freeplay_native_active.txt', '0');
		}
		catch (e:Dynamic) { trace('[NativePreview] stop failed: ' + e); }
		active = false;
		#end
	}

	/** 命令 Java 播放第 index 首，从 positionMs 起、倍速 rate */
	public static function playIndex(index:Int, positionMs:Float, rate:Float):Void
	{
		#if android
		if (!active) return;
		writeCtrl('play|' + index + '|' + Std.int(positionMs) + '|' + rate);
		#end
	}

	public static function pause():Void { #if android if (active) writeCtrl('pause'); #end }
	public static function resume():Void { #if android if (active) writeCtrl('resume'); #end }
	public static function seek(positionMs:Float):Void { #if android if (active) writeCtrl('seek|' + Std.int(positionMs)); #end }
	public static function setRate(rate:Float):Void { #if android if (active) writeCtrl('rate|' + rate); #end }

	/** 读状态：{pos, dur, playing, rate, index, err} */
	public static function readState():Null<{pos:Float, dur:Float, playing:Bool, rate:Float, index:Int, err:String}>
	{
		#if android
		if (!active || statePath.length == 0) return null;
		try
		{
			if (!FileSystem.exists(statePath)) return null;
			var line:String = StringTools.trim(File.getContent(statePath));
			var p:Array<String> = line.split('|');
			if (p.length < 5) return null;
			var idx:Int = 0;
			try { idx = Std.parseInt(p[4]); } catch (e:Dynamic) { idx = 0; }
			if (p[4] == null || p[4].length == 0) idx = 0;
			var err:String = p.length >= 6 ? p[5] : '';
			return {
				pos: Std.parseFloat(p[0]),
				dur: Std.parseFloat(p[1]),
				playing: p[2] == '1',
				rate: Std.parseFloat(p[3]),
				index: idx,
				err: err
			};
		}
		catch (e:Dynamic) { return null; }
		#else
		return null;
		#end
	}

	/** 检查 Java 引擎当前索引是否变化（回前台同步 UI 用）；变化返回新索引，否则 -1 */
	public static function pollIndexChange():Int
	{
		#if android
		if (!active) return -1;
		var st = readState();
		if (st == null) return -1;
		if (st.index != lastSyncIndex)
		{
			lastSyncIndex = st.index;
			return st.index;
		}
		#end
		return -1;
	}

	#if android
	static function writeCtrl(cmd:String):Void
	{
		if (ctrlPath.length == 0) return;
		try File.saveContent(ctrlPath, cmd) catch (e:Dynamic) {}
	}

	static function sanitize(s:String):String
	{
		if (s == null) return '';
		return StringTools.replace(StringTools.replace(s, '|', '_'), '\n', '');
	}
	#end
}

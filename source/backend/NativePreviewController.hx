package backend;

/**
 * Freeplay 原生试听后端控制器（仅 Android + 设置 nativePreviewAudio 开启时生效）。
 *
 * 与游戏同进程，所有控制/状态/列表都走 MobileUtil → Java FreeplayBridge 内存桥，
 * 不落盘。Java 引擎自己维护当前索引、切歌、写进度；媒体卡片按钮由 Java 直接响应；
 * Haxe 只在前台读状态驱动 UI，回前台时同步选中项。
 * 唯一落盘的是混音 WAV 缓存（太大不能放内存），其目录在 start 时推给 Java。
 */
class NativePreviewController
{
	#if android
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

	/** 启动引擎并推播放列表。list: 每项 {title, mod, inst, vocal, icon}（icon 为候选路径串） */
	public static function start(list:Array<{title:String, mod:String, inst:String, vocal:String, icon:String}>, startIndex:Int):Void
	{
		#if android
		if (!isEnabled()) return;
		try
		{
			// 混音 WAV 缓存目录（唯一落盘数据）推给 Java，必须早于 startNativeAudio
			var root:String = PredecodeCache.getCacheRoot();
			mobile.backend.MobileUtil.setFreeplayMixDir(root + 'native_mix');

			// 播放列表：每行 title|mod|inst|vocal|icon候选串。icon 由 Haxe 零探测拼好，
			// Java 端遍历候选挑存在的那个 —— 后台切歌时 Java 自己就能换封面，不依赖 Haxe 前台。
			var lines:Array<String> = [];
			for (item in list)
				lines.push(sanitize(item.title) + '|' + sanitize(item.mod) + '|' + sanitize(item.inst)
					+ '|' + sanitize(item.vocal) + '|' + sanitize(item.icon));
			mobile.backend.MobileUtil.setFreeplayNativeList(lines.join('\n'), startIndex);

			mobile.backend.MobileUtil.setFreeplayNativeActive(true);
			// 路径参数仅为兼容 JNI 签名，Java 侧已忽略
			mobile.backend.MobileUtil.startNativeAudio('', '', '');
			mobile.backend.MobileUtil.postFreeplayNativeCommand('stop');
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
			mobile.backend.MobileUtil.postFreeplayNativeCommand('stop');
			mobile.backend.MobileUtil.stopNativeAudio();
			mobile.backend.MobileUtil.setFreeplayNativeActive(false);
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
		if (!active) return null;
		try
		{
			var line:String = mobile.backend.MobileUtil.getFreeplayNativeState();
			if (line == null) return null;
			line = StringTools.trim(line);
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
		mobile.backend.MobileUtil.postFreeplayNativeCommand(cmd);
	}

	static function sanitize(s:String):String
	{
		if (s == null) return '';
		return StringTools.replace(StringTools.replace(s, '|', '_'), '\n', '');
	}
	#end
}

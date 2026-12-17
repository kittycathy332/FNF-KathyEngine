package mobile.backend;

#if android
import lime._internal.backend.android.JNICache;
#end

/**
 * 原生能力封装（Toast / 电量 / 充电状态 / 常亮屏幕）。
 *
 * Android 走 project/android/jni 下的 MobileBridge.java；
 * 桌面等其它平台全部降级为无副作用的中性实现，保证同一套 Lua/HScript 脚本可跨平台运行。
 */
class MobileUtil
{
	static var _keepScreenOn:Bool = false;

	// 电量/充电缓存：避免每次 UI 刷新都走 JNI
	static var _batteryLevel:Int = -2;
	static var _charging:Bool = false;
	static var _chargingWatts:Float = -1;
	static var _batteryStamp:Float = -1000;
	static inline var BATTERY_CACHE_SECONDS:Float = 5;

	public static inline function isMobile():Bool
		return FlxG.onMobile;

	public static inline function getPlatform():String
		#if android
		return 'android';
		#elseif ios
		return 'ios';
		#elseif desktop
		return 'desktop';
		#else
		return 'unknown';
		#end

	/** 轻提示 */
	public static function toast(text:String, longDuration:Bool = false):Void
	{
		if (text == null)
			return;
		#if android
		JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'toast', '(Ljava/lang/String;Z)V')(text, longDuration);
		#else
		trace('[Toast] $text');
		#end
	}

	// 5 秒缓存：UI 每帧/每秒调用都不会频繁触发 JNI
	static function refreshBatteryCache():Void
	{
		var now:Float = haxe.Timer.stamp();
		if (now - _batteryStamp < BATTERY_CACHE_SECONDS)
			return;
		_batteryStamp = now;
		_batteryLevel = getBatteryLevelRaw();
		_charging = isChargingRaw();
		_chargingWatts = getChargingWattsRaw();
	}

	/** 电量百分比（0~100；读不到时 -1；桌面固定 100） */
	public static function getBatteryLevel():Int
	{
		refreshBatteryCache();
		return _batteryLevel;
	}

	/** 是否正在充电（桌面固定 false） */
	public static function isCharging():Bool
	{
		refreshBatteryCache();
		return _charging;
	}

	static function getBatteryLevelRaw():Int
	{
		#if android
		return JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'getBatteryLevel', '()I')();
		#else
		return 100;
		#end
	}

	static function isChargingRaw():Bool
	{
		#if android
		return JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'isCharging', '()Z')();
		#else
		return false;
		#end
	}

	/** 充电功率（瓦特；设备不支持时返回 -1） */
	public static function getChargingWatts():Float
	{
		refreshBatteryCache();
		return _chargingWatts;
	}

	static function getChargingWattsRaw():Float
	{
		#if android
		return JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'getChargingWatts', '()F')();
		#else
		return -1;
		#end
	}

	/** 瓦数格式化：保留 1 位小数（12.3W）；无效值返回空串 */
	public static function formatWatts(watts:Float):String
	{
		if (watts <= 0)
			return '';
		var value:Float = Math.round(watts * 10) / 10;
		var text:String = Std.string(value);
		if (text.indexOf('.') < 0)
			text += '.0';
		return text + 'W';
	}

	/**
	 * 电量颜色：0% 红 → 100% 蓝，按 HSV 色相平滑过渡（中间经过绿/青），降低饱和度让文字更柔和。
	 */
	public static function getBatteryColor(level:Int):FlxColor
	{
		var ratio:Float = FlxMath.bound(level / 100.0, 0, 1);
		return FlxColor.fromHSB(ratio * 210.0, 0.65, 0.95);
	}

	/** 电量信息文本（仅移动端且能读到电量时返回，否则空串）。固定英文，避免默认 vcr 字体缺中文字形 */
	public static function getBatteryText():String
	{
		if (!FlxG.onMobile)
			return '';
		var level:Int = getBatteryLevel();
		if (level < 0)
			return '';
		#if android
		var text:String = 'Battery $level%';
		if (isCharging())
		{
			var wattsText:String = formatWatts(getChargingWatts());
			text += (wattsText.length > 0) ? ' (Charging $wattsText)' : ' (Charging)';
		}
		return text;
		#else
		return '';
		#end
	}

	/** 保持屏幕常亮（全局生效：同时控制系统休眠超时与窗口 flag） */
	public static function setKeepScreenOn(on:Bool):Void
	{
		// allowScreenTimeout 是 Haxe/Lime 侧的超时控制，每次都要同步
		lime.system.System.allowScreenTimeout = !on;
		if (_keepScreenOn == on)
			return;
		_keepScreenOn = on;
		#if android
		JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'setKeepScreenOn', '(Z)V')(on);
		#end
	}

	public static function getKeepScreenOn():Bool
		return _keepScreenOn;

	/** 打开游戏数据目录（Android 走 DocumentsProvider；桌面打开工作目录） */
	public static function openDataFolder():Bool
		return DataFolder.open();

	/** 打开系统图片选择器（仅 Android；桌面返回 false） */
	public static function openImagePicker(requestCode:Int):Bool
	{
		#if android
		JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'openImagePicker', '(I)V')(requestCode);
		return true;
		#else
		return false;
		#end
	}

	/** 打开系统文件选择器（SAF），mimeType 如 application/json、image/*，null=全部类型。仅 Android。 */
	public static function openFilePicker(requestCode:Int, ?mimeType:String):Bool
	{
		#if android
		JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'openFilePicker', '(ILjava/lang/String;)V')(requestCode, mimeType);
		return true;
		#else
		return false;
		#end
	}

	/** 读取 SAF content:// URI 指向的文本（JSON 等），失败返回 null。仅 Android。 */
	public static function readUriText(uri:String):String
	{
		#if android
		if (uri == null) return null;
		return JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'readUriText', '(Ljava/lang/String;)Ljava/lang/String;')(uri);
		#else
		return null;
		#end
	}

	/** 读取 SAF content:// URI 指向的二进制内容（Base64 回传），失败返回 null。仅 Android。 */
	public static function readUriBytes(uri:String):haxe.io.Bytes
	{
		#if android
		if (uri == null) return null;
		var encoded:String = JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'readUriBytesBase64', '(Ljava/lang/String;)Ljava/lang/String;')(uri);
		if (encoded == null || encoded.length == 0) return null;
		return haxe.crypto.Base64.decode(encoded);
		#else
		return null;
		#end
	}

	/**
	 *  音频播放器专用：把 SAF URI 指向的文件流式复制到应用缓存目录，返回绝对路径。
	 *  不经过 Base64，没有 16MB 上限；失败返回 null，具体原因见 getLastAudioCopyError()。
	 *  仅 Android。
	 */
	public static function copyUriToCache(uri:String, suggestedName:String):String
	{
		#if android
		if (uri == null) return null;
		return JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'copyUriToCache', '(Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;')(uri, suggestedName);
		#else
		return null;
		#end
	}

	/** 最近一次 copyUriToCache 失败原因，仅 Android。 */
	public static function getLastAudioCopyError():String
	{
		#if android
		return JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'getLastAudioCopyError', '()Ljava/lang/String;')();
		#else
		return null;
		#end
	}

	/**
	 *  把 SAF 里的图片用 Android 自带的解码器转成 PNG，返回缓存文件路径（失败 null）。
	 *  用于 jpg/webp/heif 这类引擎或 lime 不一定能直接读的格式。
	 */
	public static function decodeImageToPngFile(uri:String):String
	{
		#if android
		if (uri == null) return null;
		return JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'decodeImageToPngFile', '(Ljava/lang/String;)Ljava/lang/String;')(uri);
		#else
		return null;
		#end
	}

	/** 打开系统「另存为」对话框（ACTION_CREATE_DOCUMENT），仅 Android。 */	public static function createDocument(requestCode:Int, fileName:String, mimeType:String):Bool
	{
		#if android
		JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'createDocument', '(ILjava/lang/String;Ljava/lang/String;)V')(requestCode, fileName, mimeType);
		return true;
		#else
		return false;
		#end
	}

	/** 打开系统目录选择对话框（ACTION_OPEN_DOCUMENT_TREE），仅 Android。 */
	public static function openDocumentTree(requestCode:Int):Bool
	{
		#if android
		JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'openDocumentTree', '(I)V')(requestCode);
		return true;
		#else
		return false;
		#end
	}

	/** 写文本到 SAF content:// URI（另存为结果），仅 Android。 */
	public static function writeUriText(uri:String, text:String):Bool
	{
		#if android
		if (uri == null) return false;
		return JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'writeUriText', '(Ljava/lang/String;Ljava/lang/String;)Z')(uri, text);
		#else
		return false;
		#end
	}

	/** 在 SAF 目录 URI 下创建文件并写入（多文件保存），仅 Android。 */
	public static function writeToTree(treeUri:String, fileName:String, text:String):Bool
	{
		#if android
		if (treeUri == null) return false;
		return JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'writeToTree', '(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;)Z')(treeUri, fileName, text);
		#else
		return false;
		#end
	}

	/** 获取 SAF content:// URI 的显示文件名。仅 Android。 */
	public static function getUriDisplayName(uri:String):String
	{
		#if android
		if (uri == null) return null;
		return JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'getUriDisplayName', '(Ljava/lang/String;)Ljava/lang/String;')(uri);
		#else
		return null;
		#end
	}

	/** 把 content:// URI 写入为 PNG 文件（仅 Android） */
	public static function importImage(uri:String, destPath:String, maxSize:Int = 2048):Bool
	{
		#if android
		return JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'importImage', '(Ljava/lang/String;Ljava/lang/String;I)Z')(uri, destPath,
			maxSize);
		#else
		return false;
		#end
	}

	public static function getPackageName():String
	{
		#if android
		return JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'getPackageName', '()Ljava/lang/String;')();
		#else
		return '';
		#end
	}

	/** 安装 Java 层未捕获异常上报（写入 logDir/crash_native_*.txt） */
	public static function installCrashHandler(logDir:String):Void
	{
		#if android
		JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'installCrashHandler', '(Ljava/lang/String;)V')(logDir);
		#end
	}

	/**
	 * 重启应用（Android 走 MobileBridge.restartApp() 的 Launch Intent + 结束进程）。
	 * 桌面 / iOS 等平台不做任何事，由调用方 CrashHandler 负责降级处理。
	 * 返回是否成功发起重启，便于调用方决定是否需要降级。
	 */
	public static function restartApp():Bool
	{
		#if android
		try
		{
			JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'restartApp', '()V')();
			return true;
		}
		catch (e:Dynamic)
		{
			trace('[MobileUtil] restartApp failed: ' + Std.string(e));
			return false;
		}
		#else
		return false;
		#end
	}

	// ------------------------------------------------------------------
	// 常驻进度通知（Android 13+ 需 POST_NOTIFICATIONS 权限）
	// 桌面/iOS 全部降级为中性实现，保证同一套代码跨平台编译。
	// ------------------------------------------------------------------

	/** 是否拥有通知权限（Android 13+ 需运行时授权；低版本与桌面恒 true） */
	public static function hasNotificationPermission():Bool
	{
		#if android
		try
		{
			return JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'hasNotificationPermission', '()Z')();
		}
		catch (e:Dynamic)
		{
			return false;
		}
		#else
		return true;
		#end
	}

	/** 请求通知权限（Android 13+），桌面无操作 */
	public static function requestNotificationPermission():Void
	{
		#if android
		try
		{
			JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'requestNotificationPermission', '()V')();
		}
		catch (e:Dynamic)
		{
			trace('[MobileUtil] requestNotificationPermission failed: ' + Std.string(e));
		}
		#end
	}

	/**
	 * 显示/更新常驻进度通知。percent 0-100；title/content 可为空。
	 * 无权限时静默忽略，不会抛异常。
	 */
	public static function showProgressNotification(title:String, content:String, percent:Int):Void
	{
		#if android
		try
		{
			JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'showProgressNotification',
				'(Ljava/lang/String;Ljava/lang/String;I)V')(title, content, percent);
		}
		catch (e:Dynamic)
		{
			trace('[MobileUtil] showProgressNotification failed: ' + Std.string(e));
		}
		#end
	}

	/** 取消常驻进度通知 */
	public static function hideProgressNotification():Void
	{
		#if android
		try
		{
			JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'hideProgressNotification', '()V')();
		}
		catch (e:Dynamic)
		{
			trace('[MobileUtil] hideProgressNotification failed: ' + Std.string(e));
		}
		#end
	}

	/**
	 * 启动前台保活服务，使切后台后解码线程仍能继续运行。
	 * @param progressPath 进度契约文件的绝对路径（Haxe 线程写，Java 服务轮询）
	 * @param title        本地化后的通知标题
	 */
	public static function startPredecodeService(progressPath:String, title:String):Void
	{
		#if android
		try
		{
			JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'startPredecodeService',
				'(Ljava/lang/String;Ljava/lang/String;)V')(progressPath, title);
		}
		catch (e:Dynamic)
		{
			trace('[MobileUtil] startPredecodeService failed: ' + Std.string(e));
		}
		#end
	}

	/** 停止前台保活服务 */
	public static function stopPredecodeService():Void
	{
		#if android
		try
		{
			JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'stopPredecodeService', '()V')();
		}
		catch (e:Dynamic)
		{
			trace('[MobileUtil] stopPredecodeService failed: ' + Std.string(e));
		}
		#end
	}

	// ---- Freeplay 试听媒体卡片 ----

	public static function startFreeplayMediaService(statePath:String, controlPath:String):Void
	{
		#if android
		try
		{
			JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'startFreeplayMediaService',
				'(Ljava/lang/String;Ljava/lang/String;)V')(statePath, controlPath);
		}
		catch (e:Dynamic) { trace('[MobileUtil] startFreeplayMediaService failed: ' + Std.string(e)); }
		#end
	}

	public static function stopFreeplayMediaService():Void
	{
		#if android
		try
		{
			JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'stopFreeplayMediaService', '()V')();
		}
		catch (e:Dynamic) { trace('[MobileUtil] stopFreeplayMediaService failed: ' + Std.string(e)); }
		#end
	}

	// ---- 后台伴奏播放（切后台接管）----

	public static function startBgAudio(path:String, positionMs:Float, progressPath:String):Void
	{
		#if android
		try
		{
			JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'startBgAudio',
				'(Ljava/lang/String;JLjava/lang/String;)V')(path, Math.round(positionMs), progressPath);
		}
		catch (e:Dynamic) { trace('[MobileUtil] startBgAudio failed: ' + Std.string(e)); }
		#end
	}

	public static function stopBgAudio():Void
	{
		#if android
		try
		{
			JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'stopBgAudio', '()V')();
		}
		catch (e:Dynamic) { trace('[MobileUtil] stopBgAudio failed: ' + Std.string(e)); }
		#end
	}

	// ---- Freeplay 原生音频后端（完整版）----

	public static function startNativeAudio(ctrlPath:String, statePath:String, navPath:String):Void
	{
		#if android
		try
		{
			JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'startNativeAudio',
				'(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;)V')(ctrlPath, statePath, navPath);
		}
		catch (e:Dynamic) { trace('[MobileUtil] startNativeAudio failed: ' + Std.string(e)); }
		#end
	}

	public static function stopNativeAudio():Void
	{
		#if android
		try
		{
			JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'stopNativeAudio', '()V')();
		}
		catch (e:Dynamic) { trace('[MobileUtil] stopNativeAudio failed: ' + Std.string(e)); }
		#end
	}

	// ---- Freeplay 进程内内存桥（取代所有 freeplay_*.txt 文件通信）----

	public static function pushFreeplayCardState(title:String, mod:String, durationMs:Float,
		positionMs:Float, playing:Bool, index:Int, total:Int):Void
	{
		#if android
		try
		{
			JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'pushFreeplayCardState',
				'(Ljava/lang/String;Ljava/lang/String;JJZII)V')(
				title, mod, Math.round(durationMs), Math.round(positionMs), playing, index, total);
		}
		catch (e:Dynamic) {}
		#end
	}

	public static function pollFreeplayMediaCommand():String
	{
		#if android
		try
		{
			return JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'pollFreeplayMediaCommand',
				'()Ljava/lang/String;')();
		}
		catch (e:Dynamic) { return null; }
		#else
		return null;
		#end
	}

	public static function setFreeplayIconPath(absPath:String):Void
	{
		#if android
		try
		{
			JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'setFreeplayIconPath',
				'(Ljava/lang/String;)V')(absPath);
		}
		catch (e:Dynamic) {}
		#end
	}

	public static function clearFreeplayIcon():Void
	{
		#if android
		try { JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'clearFreeplayIcon', '()V')(); }
		catch (e:Dynamic) {}
		#end
	}

	public static function setFreeplayNativeList(joined:String, startIndex:Int):Void
	{
		#if android
		try
		{
			JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'setFreeplayNativeList',
				'(Ljava/lang/String;I)V')(joined, startIndex);
		}
		catch (e:Dynamic) {}
		#end
	}

	public static function postFreeplayNativeCommand(cmd:String):Void
	{
		#if android
		try
		{
			JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'postFreeplayNativeCommand',
				'(Ljava/lang/String;)V')(cmd);
		}
		catch (e:Dynamic) {}
		#end
	}

	public static function getFreeplayNativeState():String
	{
		#if android
		try
		{
			return JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'getFreeplayNativeState',
				'()Ljava/lang/String;')();
		}
		catch (e:Dynamic) { return null; }
		#else
		return null;
		#end
	}

	public static function setFreeplayNativeActive(v:Bool):Void
	{
		#if android
		try
		{
			JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'setFreeplayNativeActive',
				'(Z)V')(v);
		}
		catch (e:Dynamic) {}
		#end
	}

	public static function setFreeplayMixDir(dir:String):Void
	{
		#if android
		try
		{
			JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'setFreeplayMixDir',
				'(Ljava/lang/String;)V')(dir);
		}
		catch (e:Dynamic) {}
		#end
	}

	/** 播放模式：0单曲循环 1列表循环 2顺序播放 */
	public static function pushFreeplayPlayMode(mode:Int):Void
	{
		#if android
		try
		{
			JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'pushFreeplayPlayMode', '(I)V')(mode);
		}
		catch (e:Dynamic) {}
		#end
	}

	public static function getFreeplayPlayMode():Int
	{
		#if android
		try { return JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'getFreeplayPlayMode', '()I')(); }
		catch (e:Dynamic) { return 1; }
		#else
		return 1;
		#end
	}

	/** X 关闭请求：独立标志位，两条试听路径通用 */
	public static function isFreeplayStopRequested():Bool
	{
		#if android
		try { return JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'isFreeplayStopRequested', '()Z')(); }
		catch (e:Dynamic) { return false; }
		#else
		return false;
		#end
	}

	public static function clearFreeplayStopRequest():Void
	{
		#if android
		try { JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'clearFreeplayStopRequest', '()V')(); }
		catch (e:Dynamic) {}
		#end
	}
}

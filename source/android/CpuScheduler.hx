package android;

/**
 * Android CPU 调度辅助。
 *
 * 策略由 backend.ClientPrefs.data.cpuScheduleMode 决定：
 *   OFF       完全不动系统调度
 *   PRIORITY  仅提高主线程优先级（默认），加载线程降为后台优先级
 *   BIG_CORES 在 PRIORITY 基础上：主线程绑可见的中大核，加载线程避开最强核
 *
 * 加载线程的绑核基准是应用实际可见的核心集合（cpuset 允许的范围），
 * 而不是 sysfs 里的全部核心——物理小核通常不在应用 cpuset 内，绑了会失败。
 * 非 Android / 非 cpp 平台全部为空操作。所有 native 调用都带失败降级：
 * 读不到 sysfs、cpuset 不允许、sched_setaffinity 返回错误时保持系统默认调度。
 */
#if (cpp && android)
@:cppFileCode('
#include <sched.h>
#include <sys/resource.h>
#include <unistd.h>
')
#end
class CpuScheduler
{
	static var originalPriority:Int = 0;
	static var originalMask:Int = 0;
	static var stored:Bool = false;
	static var cachedBigMask:Int = -1;
	static var cachedBgMask:Int = -1;
	static var statusLogged:Bool = false;
	static var bgStatusLogged:Bool = false;

	public static function apply():Void
	{
		#if (cpp && android)
		var mode:String = backend.ClientPrefs.data.cpuScheduleMode;
		if (mode == null) mode = 'PRIORITY';

		if (!stored)
		{
			originalPriority = nativeGetPriority();
			originalMask = nativeGetAffinity();
			stored = true;
		}

		var requestedMask:Int = 0;
		switch (mode)
		{
			case 'OFF':
				restore();
			case 'PRIORITY':
				nativeSetPriority(-4); // THREAD_PRIORITY_DISPLAY
				if (originalMask != 0) nativeSetAffinity(originalMask);
			case 'BIG_CORES':
				nativeSetPriority(-4);
				requestedMask = getBigCoreMask();
				if (requestedMask != 0) nativeSetAffinity(requestedMask);
			default:
				nativeSetPriority(-4);
		}
		logStatusOnce(mode, requestedMask);
		#end
	}

	/** 只读：返回当前线程的 CPU 亲和性 mask，便于 adb / 诊断浮层核对。 */
	public static function getCurrentMask():Int
	{
		#if (cpp && android)
		return nativeGetAffinity();
		#else
		return 0;
		#end
	}

	public static function restore():Void
	{
		#if (cpp && android)
		if (!stored) return;
		nativeSetPriority(originalPriority);
		if (originalMask != 0) nativeSetAffinity(originalMask);
		#end
	}

	/**
	 * 加载线程走后台优先级，并在 BIG_CORES 模式下避开最强核，
	 * 把 X3 / 超大核尽量留给游戏主线程。探测失败时只降优先级、不绑核。
	 */
	public static function applyForLoadingThread():Void
	{
		#if (cpp && android)
		var mode:String = backend.ClientPrefs.data.cpuScheduleMode;
		if (mode == null || mode == 'OFF') return;
		nativeSetPriority(10); // THREAD_PRIORITY_BACKGROUND，低于主线程的 -4
		if (mode == 'BIG_CORES')
		{
			var mask:Int = getBackgroundMask();
			if (mask != 0) nativeSetAffinity(mask);
			logBgStatusOnce(mask);
		}
		#end
	}

	/** 设置页改值时调用，立即生效。 */
	public static function refresh():Void
	{
		apply();
	}

	static function logStatusOnce(mode:String, requestedMask:Int):Void
	{
		#if (cpp && android)
		if (statusLogged) return;
		statusLogged = true;
		trace('[CpuScheduler] mode=' + mode
			+ ' originalMask=' + originalMask
			+ ' requestedMask=' + requestedMask
			+ ' currentMask=' + nativeGetAffinity()
			+ ' priority=' + nativeGetPriority());
		#end
	}

	static function logBgStatusOnce(mask:Int):Void
	{
		#if (cpp && android)
		if (bgStatusLogged) return;
		bgStatusLogged = true;
		trace('[CpuScheduler] loadingThreadMask=' + mask
			+ ' visibleMask=' + originalMask
			+ ' currentMask=' + nativeGetAffinity()
			+ ' priority=' + nativeGetPriority());
		#end
	}

	/**
	 * 后台线程可用的核心 = 应用可见核心 - 频率最高的那颗。
	 * 用 originalMask（cpuset 允许的核）当基准，绝不用 sysfs 的全部核心，
	 * 否则会尝试绑到应用不可见的物理小核而返回 EINVAL。
	 * 频率读不到 / 只剩 1 个可见核 / 结果为空时返回 0，表示不绑核。
	 */
	static function getBackgroundMask():Int
	{
		#if (cpp && android)
		if (cachedBgMask >= 0) return cachedBgMask;
		cachedBgMask = 0;

		var visible:Int = originalMask;
		if (visible == 0) visible = nativeGetAffinity();
		if (visible == 0) return 0;

		var cores:Array<Int> = [];
		for (i in 0...31)
			if ((visible & (1 << i)) != 0) cores.push(i);
		if (cores.length <= 1) return 0; // 只有一个核，不排除，保持默认

		var bestCore:Int = -1;
		var bestFreq:Int = 0;
		for (core in cores)
		{
			var freq:Int = readCoreMaxFreq(core);
			if (freq > bestFreq)
			{
				bestFreq = freq;
				bestCore = core;
			}
		}
		// 读不到任何频率信息就不猜，保持系统默认调度（兼容性优先）
		if (bestCore < 0 || bestFreq <= 0) return 0;

		var mask:Int = visible & ~(1 << bestCore);
		if (mask == 0 || mask == visible) return 0;
		cachedBgMask = mask;
		return mask;
		#else
		return 0;
		#end
	}

	static function getBigCoreMask():Int
	{
		#if (cpp && android)
		if (cachedBigMask >= 0) return cachedBigMask;

		var cores:Array<Int> = getOnlineCores();
		if (cores.length <= 1)
		{
			cachedBigMask = 0;
			return 0;
		}

		var freqs:Array<{core:Int, freq:Int}> = [];
		var maxFreq:Int = 0;
		for (core in cores)
		{
			// 部分 ROM 不允许普通应用读 cpuinfo_max_freq，依次回退到 scaling_max_freq
			// 和 scaling_available_frequencies（取列表最大值）。
			var freq:Int = readCoreMaxFreq(core);
			if (freq <= 0) continue;
			freqs.push({core: core, freq: freq});
			if (freq > maxFreq) maxFreq = freq;
		}

		cachedBigMask = 0;
		if (maxFreq <= 0 || freqs.length <= 1) return 0;

		// 取达到最高频率 70% 以上的核心（覆盖中核 + 大核），最多 6 个。
		var threshold:Float = maxFreq * 0.7;
		var selected:Array<{core:Int, freq:Int}> = [];
		for (f in freqs)
			if (f.freq >= threshold && f.core >= 0 && f.core < 31) selected.push(f);

		selected.sort(function(a, b) return b.freq > a.freq ? 1 : (b.freq < a.freq ? -1 : a.core - b.core));
		if (selected.length > 6) selected = selected.slice(0, 6);

		// 如果设备所有核心频率一致，说明系统没有明显大小核，不做绑核。
		if (selected.length >= freqs.length) return 0;

		var mask:Int = 0;
		for (f in selected) mask |= (1 << f.core);
		cachedBigMask = mask;
		return mask;
		#else
		return 0;
		#end
	}

	static function getOnlineCores():Array<Int>
	{
		#if (cpp && android)
		var result:Array<Int> = [];
		var text:String = '';
		try text = sys.io.File.getContent('/sys/devices/system/cpu/possible') catch (e:Dynamic) {}
		if (text == null || StringTools.trim(text).length == 0)
		{
			for (i in 0...8) result.push(i);
			return result;
		}
		for (part in StringTools.trim(text).split(','))
		{
			var range:Array<String> = part.split('-');
			if (range.length == 2)
			{
				var from:Int = Std.parseInt(StringTools.trim(range[0]));
				var to:Int = Std.parseInt(StringTools.trim(range[1]));
				if (from >= 0 && to >= from)
					for (i in from...to + 1) if (i < 31) result.push(i);
			}
			else
			{
				var only:Int = Std.parseInt(StringTools.trim(part));
				if (only >= 0 && only < 31) result.push(only);
			}
		}
		return result;
		#else
		return [];
		#end
	}

	static function readCoreMaxFreq(core:Int):Int
	{
		#if (cpp && android)
		var base:String = '/sys/devices/system/cpu/cpu' + core + '/cpufreq/';
		var freq:Int = readIntFile(base + 'cpuinfo_max_freq');
		if (freq > 0) return freq;
		freq = readIntFile(base + 'scaling_max_freq');
		if (freq > 0) return freq;
		return readMaxFromListFile(base + 'scaling_available_frequencies');
		#else
		return 0;
		#end
	}

	static function readMaxFromListFile(path:String):Int
	{
		#if (cpp && android)
		try
		{
			var text:String = StringTools.trim(sys.io.File.getContent(path));
			var parts:Array<String> = text.split(' ');
			var best:Int = 0;
			for (part in parts)
			{
				var token:String = StringTools.trim(part);
				if (!~/^\d+$/.match(token)) continue;
				var value:Int = Std.parseInt(token);
				if (value > best) best = value;
			}
			return best;
		}
		catch (e:Dynamic) {}
		#end
		return 0;
	}

	static function readIntFile(path:String):Int
	{
		#if (cpp && android)
		try
		{
			var text:String = StringTools.trim(sys.io.File.getContent(path));
			// Static targets (cpp) cannot compare Int with null, and Std.parseInt returns Null<Int>.
			// Validate as digits first so the parse itself can never yield null.
			if (!~/^\d+$/.match(text)) return -1;
			var value:Int = Std.parseInt(text);
			return value > 0 ? value : -1;
		}
		catch (e:Dynamic) {}
		#end
		return -1;
	}

	#if (cpp && android)
	static function nativeSetPriority(nice:Int):Bool
	{
		var ok:Bool = false;
		untyped __cpp__('{0} = (setpriority(PRIO_PROCESS, 0, {1}) == 0);', ok, nice);
		if (!ok)
		{
			// setpriority 在某些 ROM 上会被拒绝，退回 Android 框架接口。
			try
			{
				var setter:Dynamic = lime.system.JNI.createStaticMethod('android/os/Process', 'setThreadPriority', '(I)V');
				setter(nice);
				ok = true;
			}
			catch (e:Dynamic) {}
		}
		return ok;
	}

	static function nativeGetPriority():Int
	{
		var value:Int = 0;
		untyped __cpp__('{0} = getpriority(PRIO_PROCESS, 0);', value);
		if (value < -20 || value > 19) return 0;
		return value;
	}

	static function nativeSetAffinity(mask:Int):Bool
	{
		var ok:Bool = false;
		untyped __cpp__('
			cpu_set_t __kathyCpuSet;
			CPU_ZERO(&__kathyCpuSet);
			int __kathyMask = {1};
			for (int __kathyI = 0; __kathyI < 31; ++__kathyI)
				if (__kathyMask & (1 << __kathyI)) CPU_SET(__kathyI, &__kathyCpuSet);
			{0} = (sched_setaffinity(0, sizeof(cpu_set_t), &__kathyCpuSet) == 0);
		', ok, mask);
		return ok;
	}

	static function nativeGetAffinity():Int
	{
		var mask:Int = 0;
		untyped __cpp__('
			cpu_set_t __kathyCpuSet;
			CPU_ZERO(&__kathyCpuSet);
			int __kathyMask = 0;
			if (sched_getaffinity(0, sizeof(cpu_set_t), &__kathyCpuSet) == 0)
				for (int __kathyI = 0; __kathyI < 31; ++__kathyI)
					if (CPU_ISSET(__kathyI, &__kathyCpuSet)) __kathyMask |= (1 << __kathyI);
			{0} = __kathyMask;
		', mask);
		return mask;
	}
	#else
	static function nativeSetPriority(nice:Int):Bool return false;
	static function nativeGetPriority():Int return 0;
	static function nativeSetAffinity(mask:Int):Bool return false;
	static function nativeGetAffinity():Int return 0;
	#end
}

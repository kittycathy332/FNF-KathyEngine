package backend;

#if cpp
#if windows
@:cppFileCode('
#include <windows.h>
// 不依赖 psapi.h / psapi.lib：自己声明所需结构体与函数原型。
// GetProcessMemoryInfo 在 Win7+ 由 kernel32.dll 导出，用动态加载避免链接期依赖。
typedef struct _PMEM_COUNTERS {
	DWORD cb;
	DWORD PageFaultCount;
	SIZE_T PeakWorkingSetSize;
	SIZE_T WorkingSetSize;
	SIZE_T QuotaPeakPagedPoolUsage;
	SIZE_T QuotaPagedPoolUsage;
	SIZE_T QuotaPeakNonPagedPoolUsage;
	SIZE_T QuotaNonPagedPoolUsage;
	SIZE_T PagefileUsage;
	SIZE_T PeakPagefileUsage;
	SIZE_T PrivateUsage;
} PMEM_COUNTERS;
typedef BOOL (WINAPI *PMEM_GET_INFO)(HANDLE, PMEM_COUNTERS*, DWORD);
static double pmem_ws = 0, pmem_commit = 0;
static void pmemRead() {
	pmem_ws = 0; pmem_commit = 0;
	HMODULE k32 = GetModuleHandleA("kernel32.dll");
	if (k32 == NULL) return;
	PMEM_GET_INFO fn = (PMEM_GET_INFO)GetProcAddress(k32, "K32GetProcessMemoryInfo");
	if (fn == NULL) {
		// 极老系统回退到 psapi.dll
		k32 = LoadLibraryA("psapi.dll");
		if (k32 == NULL) return;
		fn = (PMEM_GET_INFO)GetProcAddress(k32, "GetProcessMemoryInfo");
		if (fn == NULL) return;
	}
	PMEM_COUNTERS pmc;
	ZeroMemory(&pmc, sizeof(pmc));
	pmc.cb = sizeof(pmc);
	if (!fn(GetCurrentProcess(), &pmc, sizeof(pmc))) return;
	pmem_ws = (double)pmc.WorkingSetSize;
	pmem_commit = (double)pmc.PrivateUsage;
}
')
#end
#if (ios || mac)
@:cppFileCode('
#include <mach/mach.h>
static double pmem_ws = 0, pmem_commit = 0;
static void pmemRead() {
	pmem_ws = 0; pmem_commit = 0;
	mach_task_basic_info info;
	mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
	if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &count) == KERN_SUCCESS) {
		pmem_ws = (double)info.resident_size;
		pmem_commit = (double)info.virtual_size;
	}
}
')
#end
#end
/**
 * 真实进程内存读取（对齐任务管理器口径），与 hxcpp GC 的 USAGE/RESERVED 区分开。
 *
 * Windows: GetProcessMemoryInfo → WorkingSetSize / PrivateUsage（专用工作量 / 专用提交量）
 * macOS/iOS: task_info(MACH_TASK_BASIC_INFO) → resident_size / virtual_size
 * Linux/Android: /proc/self/status → VmRSS / VmSize（常驻集 / 虚拟提交）
 * 其它平台: 返回 0，UI 侧自动隐藏对应行。
 *
 * 调用方每帧 read()，内部节流，实际系统 API 调用不超过每 0.5 秒一次。
 */
class ProcessMemory
{
	public var workingSet(get, never):Float;   // 专用工作量（物理 RAM 中）
	public var commit(get, never):Float;       // 专用提交量（含页面文件）
	public var peakWorkingSet(get, never):Float;
	public var peakCommit(get, never):Float;
	public var supported(get, never):Bool;

	private static var _inst:ProcessMemory = null;
	public static function get():ProcessMemory
	{
		if (_inst == null) _inst = new ProcessMemory();
		return _inst;
	}

	private var _ws:Float = 0;
	private var _commit:Float = 0;
	private var _peakWs:Float = 0;
	private var _peakCommit:Float = 0;
	private var _lastQuery:Float = -1e30;
	private static inline var QUERY_INTERVAL:Float = 0.5;

	private function new() {}

	private inline function get_workingSet():Float return _ws;
	private inline function get_commit():Float return _commit;
	private inline function get_peakWorkingSet():Float return _peakWs;
	private inline function get_peakCommit():Float return _peakCommit;
	private inline function get_supported():Bool return _ws > 0 || _commit > 0;

	/** 每帧调用即可；内部节流。 */
	public function read():Void
	{
		var now:Float = haxe.Timer.stamp();
		if (now - _lastQuery < QUERY_INTERVAL) return;
		_lastQuery = now;

		var ws:Float = 0;
		var cm:Float = 0;

		#if cpp
		#if (windows || ios || mac)
		try
		{
			untyped __cpp__('pmemRead(); {0} = pmem_ws; {1} = pmem_commit;', ws, cm);
		}
		catch (e:Dynamic) {}
		#elseif (linux || android)
		ws = readProcStatus("VmRSS");
		cm = readProcStatus("VmSize");
		#end
		#end

		_ws = ws;
		_commit = cm;
		if (ws > _peakWs) _peakWs = ws;
		if (cm > _peakCommit) _peakCommit = cm;
	}

	#if cpp
	#if (linux || android)
	private function readProcStatus(key:String):Float
	{
		try
		{
			var line:String = sys.io.File.getContent('/proc/self/status');
			for (l in line.split('\n'))
			{
				if (l.indexOf(key) == 0)
				{
					var parts:Array<String> = l.split(' ');
					for (p in parts)
					{
						var v:Float = Std.parseFloat(p);
						if (v > 0) return v * 1024; // kB → B
					}
				}
			}
		}
		catch (e:Dynamic) {}
		return 0;
	}
	#end
	#end
}

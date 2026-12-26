package psychlua;

import backend.ClientPrefs;
import psychlua.compat.CompatData;
import psychlua.compat.CompatDetect;

/**
 * Lua API 兼容版本路由：
 *  - 'auto'   -> 自动识别（模组脚本 + 谱面格式 + healthBar 成员，见 CompatAutoDetect/CompatDetect）
 *  - '1.0.4'  -> KathyEngine 原生行为（默认回落）
 *  - '0.7.3'  -> 兼容 PE 0.7.3 旧脚本（默认参数与 0.7.3 一致）
 *  - '0.6.3'  -> 兼容 PE 0.6.3 旧脚本（默认参数与 0.6.3 一致）
 *
 * 严格模式（ClientPrefs.apiMultiVersionCompat=false，默认）：
 *  只暴露目标版本存在的 Psych 原生 API，同名 API 使用目标版本的语义。
 *  兼容模式（开关打开）：目标版本优先（最后注册，覆盖同名实现），
 *  再补其它版本独有的 API；KathyEngine 自有扩展始终不受裁剪。
 *
 * 自动识别只影响 resolveVersion() 的结果；手动选中 0.6.3/0.7.3/1.0.4 时手动值优先。
 * 每次保存的仍是用户选项，识别结果只保存在内存里，不写存档。
 */
class LuaCompatRouter
{
	public static final VERSION_1_0_4:String = '1.0.4';
	public static final VERSION_0_7_3:String = '0.7.3';
	public static final VERSION_0_6_3:String = '0.6.3';
	public static final VERSION_AUTO:String = 'auto';

	public static final VERSIONS:Array<String> =
		[VERSION_AUTO, VERSION_1_0_4, VERSION_0_7_3, VERSION_0_6_3];

	// ===== 版本专属 API 名单（仅 Psych 原生；Kathy 自有扩展不在其中）=====
	// 这些名单保留作兼容性文档与 CompatData 未覆盖到的回退；常规判断走 CompatData 的完整掩码。
	// 0.6.3 有、0.7.3 起改名为 changeDiscordPresence
	public static final API_063_ONLY:Array<String> = ['changePresence'];
	// 0.6.3 / 0.7.3 有、1.0.4 移除
	public static final API_LEGACY:Array<String> =
		['getScore', 'getHits', 'getMisses', 'getGlobalFromScript', 'setGlobalFromScript'];
	// 0.7.3 起才有（0.6.3 没有）：完整名单由 CompatData 的版本掩码给出。
	public static final API_073_PLUS:Array<String> =
		['changeDiscordPresence', 'runHaxeFunction', 'createCallback', 'createGlobalCallback', 'addHaxeLibrary'];
	// 1.0.4 新增（0.7.3 不存在）
	public static final API_104_ONLY:Array<String> =
	[
		'loadMultipleFrames', 'updateScoreText',
		'setCameraScroll', 'setCameraFollowPoint', 'addCameraScroll', 'addCameraFollowPoint',
		'getCameraScrollX', 'getCameraScrollY', 'getCameraFollowX', 'getCameraFollowY',
		'addToGroup', 'getTranslationPhrase', 'getFileTranslation'
	];
	// 两个官方 0.6.x/0.7.x 中被注释掉、任何官方版本都不存在的旧 shim
	public static final API_SHIM_ONLY:Array<String> =
		['getPropertyAdvanced', 'setPropertyAdvanced'];

	/** 用户保存的原始选项；非法值回落为 1.0.4。 */
	public static function selected():String
	{
		var v:String = ClientPrefs.data.luaCompatVersion;
		if (v == null || !VERSIONS.contains(v)) return VERSION_1_0_4;
		return v;
	}

	public static inline function isAuto():Bool
		return selected() == VERSION_AUTO;

	/** 严格模式：只暴露 luaCompatVersion 对应的 API。 */
	public static inline function isStrict():Bool
		return !ClientPrefs.data.apiMultiVersionCompat;

	/** 目标版本是否允许暴露给定版本专属的 API。 */
	public static function versionAllowed(version:String):Bool
	{
		if (version == VERSION_AUTO) version = resolveVersion();
		if (isStrict())
			return resolveVersion() == version;
		return true;
	}

	/**
	 * 兼容模式下按「其它版本在前、目标版本最后」的顺序注册，
	 * 让目标版本的实现靠注册顺序覆盖同名回调；严格模式只返回目标版本。
	 */
	public static function registrationOrder():Array<String>
	{
		var target:String = resolveVersion();
		if (isStrict()) return [target];
		var others:Array<String> = [];
		for (v in VERSIONS)
			if (v != VERSION_AUTO && v != target) others.push(v);
		others.push(target);
		return others;
	}

	/** 某个 API 是否属于给定版本（Psych 原生口径；Kathy 扩展视作始终存在）。 */
	public static function apiExistsIn(api:String, version:String):Bool
	{
		if (version == VERSION_AUTO) version = resolveVersion();
		if (API_SHIM_ONLY.indexOf(api) >= 0) return false;

		// CompatData 由官方 0.6.3/0.7.3/1.0.4 源码树生成，覆盖全部 395 个函数及其版本掩码。
		var psychMask:Int = CompatDetect.psychApiMask(api, false);
		if (psychMask >= 0)
			return (psychMask & CompatDetect.maskForVersion(version)) != 0;

		// 不在 CompatData 里的名字是 Kathy 自有扩展/平台函数：绝不因版本被裁掉。
		// 保留旧名单作为手工维护时的兜底（例如未来新增但尚未重生成 CompatData 的 API）。
		if (API_063_ONLY.indexOf(api) >= 0) return version == VERSION_0_6_3;
		if (API_LEGACY.indexOf(api) >= 0) return version == VERSION_0_6_3 || version == VERSION_0_7_3;
		if (API_073_PLUS.indexOf(api) >= 0) return version != VERSION_0_6_3;
		if (API_104_ONLY.indexOf(api) >= 0) return version == VERSION_1_0_4;
		return true;
	}

	/** 严格模式下该 API 是否应注册；兼容模式下除官方 shim 外全部注册。 */
	public static function apiAllowed(api:String):Bool
	{
		if (isStrict())
			return apiExistsIn(api, resolveVersion());
		return API_SHIM_ONLY.indexOf(api) < 0 ? true : ClientPrefs.data.apiMultiVersionCompat;
	}

	/**
	 * 严格模式下把不属于目标版本的已注册回调从 Lua 全局表删除。
	 * 很多回调是无条件注册的，只在个别调用点套 apiAllowed 不够；这里统一收口。
	 * 只在严格模式执行；兼容模式保持全部 API 可见。
	 */
	#if LUA_ALLOWED
	public static function filterLuaApi(lua:State):Void
	{
		if (lua == null || !isStrict()) return;
		for (name in CompatData.FUNC_MASK.keys())
		{
			if (!apiAllowed(name))
			{
				Lua.pushnil(lua);
				Lua.setglobal(lua, name);
			}
		}
	}
	#else
	/** No Lua runtime on this target; kept so built-in callers do not need an #if. */
	public static inline function filterLuaApi(lua:Dynamic):Void {}
	#end

	/**
	 * 解析出实际生效的兼容版本。
	 * 手动 0.6.3/0.7.3/1.0.4 始终优先；只有 auto 才使用运行时识别结果，
	 * 识别不到证据时保持原生 1.0.4。
	 */
	public static function resolveVersion():String
	{
		var v:String = selected();
		if (v == VERSION_AUTO)
		{
			var detected:String = CompatAutoDetect.effectiveVersion();
			return detected != null ? detected : VERSION_1_0_4;
		}
		return v;
	}

	/** setObjectCamera 默认 camera 字符串。0.6.3/0.7.3 是空字符串，1.0.4 是 'game'。 */
	public static function defaultCamera():String
	{
		return switch (resolveVersion())
		{
			case VERSION_0_6_3, VERSION_0_7_3: '';
			default: 'game';
		};
	}

	/** doTween* / noteTween* 默认 ease。0.6.3/0.7.3 无默认，1.0.4 是 'linear'。 */
	public static function defaultEase():String
	{
		return switch (resolveVersion())
		{
			case VERSION_0_6_3, VERSION_0_7_3: null;
			default: 'linear';
		};
	}

	/** 未传 ease 时的运行时兜底；旧版虽然必填，但脚本通常都会传值。 */
	public static function resolveEase(?ease:String):String
	{
		if (ease != null) return ease;
		var def:String = defaultEase();
		return def != null ? def : 'linear';
	}

	/** makeAnimatedLuaSprite / loadFrames 默认 spriteType。0.6.3/0.7.3 是 'sparrow'，1.0.4 是 'auto'。 */
	public static function defaultSpriteType():String
	{
		return switch (resolveVersion())
		{
			case VERSION_0_6_3, VERSION_0_7_3: 'sparrow';
			default: 'auto';
		};
	}

	/** setHealth 默认 value。0.6.3 与 0.7.3 都是 0，1.0.4 改为 1。 */
	public static function defaultHealth():Float
	{
		return resolveVersion() == VERSION_1_0_4 ? 1 : 0;
	}

	/** mouseClicked/Pressed/Released 默认 button。0.6.3/0.7.3 必填无默认，1.0.4 是 'left'。 */
	public static function defaultMouseButton():String
	{
		return switch (resolveVersion())
		{
			case VERSION_0_6_3, VERSION_0_7_3: null;
			default: 'left';
		};
	}

	/** getMouseX/Y 默认 camera。0.6.3/0.7.3 必填无默认，1.0.4 是 'game'。 */
	public static function defaultMouseCamera():String
	{
		return switch (resolveVersion())
		{
			case VERSION_0_6_3, VERSION_0_7_3: '';
			default: 'game';
		};
	}

	/** keyJustPressed/Pressed/Released 默认 name。0.6.3 必填无默认，0.7.3/1.0.4 是空字符串。 */
	public static function defaultKeyName():String
	{
		return switch (resolveVersion())
		{
			case VERSION_0_6_3: null;
			default: '';
		};
	}

	/** precacheImage 的 allowGPU 参数：0.7.3 与 1.0.4 支持，0.6.3 不支持。 */
	public static function supportsAllowGPU():Bool
	{
		return resolveVersion() != VERSION_0_6_3;
	}

	/** getObjectOrder/setObjectOrder/removeLuaSprite 的 group 参数仅 1.0.4 支持。 */
	public static inline function supportsGroupArg():Bool
		return resolveVersion() == VERSION_1_0_4;

	public static inline function is063():Bool
		return resolveVersion() == VERSION_0_6_3;

	public static inline function is073():Bool
		return resolveVersion() == VERSION_0_7_3;

	public static inline function is104():Bool
		return resolveVersion() == VERSION_1_0_4;

	/** 是否为旧版 PE 兼容模式（0.6.3 / 0.7.3）。 */
	public static function isLegacy():Bool
	{
		return resolveVersion() == VERSION_0_6_3 || resolveVersion() == VERSION_0_7_3;
	}

	/** 选项菜单下的状态行，与实际生效版本保持同一来源。 */
	public static function statusLine():String
	{
		var sel:String = selected();
		var effective:String = resolveVersion();
		if (sel != VERSION_AUTO) return '当前: ' + effective + ' (手动指定)';
		var source:String = CompatAutoDetect.source();
		if (CompatAutoDetect.hasConflict()) return '证据互相矛盾, 回落到 ' + effective;
		if (source == 'song' || source == 'modsong' || source == 'mod')
		{
			var why:String = (source == 'song') ? '谱面格式' : (source == 'modsong' ? '模组脚本 + 谱面格式' : '模组脚本');
			return '当前: ' + effective + ' (自动识别: ' + why + ')';
		}
		return '未识别到版本特征, 保持 ' + effective;
	}
}

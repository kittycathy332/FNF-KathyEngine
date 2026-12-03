package psychlua;

import backend.ClientPrefs;

/**
 * Lua API 兼容版本路由：
 *  - '1.0.4'  -> KathyEngine 原生行为（默认）
 *  - '0.7.3'  -> 兼容 PE 0.7.3 旧脚本（默认参数与 0.7.3 一致）
 *  - '0.6.3'  -> 兼容 PE 0.6.3 旧脚本（默认参数与 0.6.3 一致）
 *  - 'auto'   -> 仅用于迁移老存档，等价于 1.0.4（设置界面已移除）
 *
 * 严格模式（ClientPrefs.apiMultiVersionCompat=false，默认）：
 *  只注册目标版本存在的 Psych 原生 API，同名 API 使用目标版本的语义。
 *  兼容模式（开关打开）：目标版本优先（最后注册，覆盖同名实现），
 *  再补其它版本独有的 API；KathyEngine 自有扩展始终不受裁剪。
 *
 * 仿照 source/states/editors/ChartingRouter.hx 的设计。
 */
class LuaCompatRouter
{
	public static final VERSION_1_0_4:String = '1.0.4';
	public static final VERSION_0_7_3:String = '0.7.3';
	public static final VERSION_0_6_3:String = '0.6.3';
	public static final VERSION_AUTO:String = 'auto';

	public static final VERSIONS:Array<String> =
		[VERSION_1_0_4, VERSION_0_7_3, VERSION_0_6_3];

	// ===== 版本专属 API 名单（仅 Psych 原生；Kathy 自有扩展不在其中）=====
	// 0.6.3 有、0.7.3 起改名为 changeDiscordPresence
	public static final API_063_ONLY:Array<String> = ['changePresence'];
	// 0.6.3 / 0.7.3 有、1.0.4 移除
	public static final API_LEGACY:Array<String> =
		['getScore', 'getHits', 'getMisses', 'getGlobalFromScript', 'setGlobalFromScript'];
	// 0.7.3 起才有（0.6.3 没有）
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

	/** 严格模式：只暴露 luaCompatVersion 对应的 API。 */
	public static inline function isStrict():Bool
		return !ClientPrefs.data.apiMultiVersionCompat;

	/** 目标版本是否允许暴露给定版本专属的 API。 */
	public static function versionAllowed(version:String):Bool
	{
		if (version == VERSION_AUTO) version = VERSION_1_0_4;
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
			if (v != target) others.push(v);
		others.push(target);
		return others;
	}

	/** 某个 API 是否属于给定版本（Psych 原生口径）。 */
	public static function apiExistsIn(api:String, version:String):Bool
	{
		if (API_063_ONLY.indexOf(api) >= 0) return version == VERSION_0_6_3;
		if (API_LEGACY.indexOf(api) >= 0) return version == VERSION_0_6_3 || version == VERSION_0_7_3;
		if (API_073_PLUS.indexOf(api) >= 0) return version != VERSION_0_6_3;
		if (API_104_ONLY.indexOf(api) >= 0) return version == VERSION_1_0_4;
		if (API_SHIM_ONLY.indexOf(api) >= 0) return false;
		return true; // 三个版本共有的 API
	}

	/** 严格模式下该 API 是否应注册；兼容模式下除官方 shim 外全部注册。 */
	public static function apiAllowed(api:String):Bool
	{
		if (isStrict())
			return apiExistsIn(api, resolveVersion());
		return API_SHIM_ONLY.indexOf(api) < 0 ? true : ClientPrefs.data.apiMultiVersionCompat;
	}

	/** 解析出实际生效的兼容版本（'auto' 暂时映射为 1.0.4）。 */
	public static function resolveVersion():String
	{
		var v:String = ClientPrefs.data.luaCompatVersion;
		if (v == null || VERSIONS.indexOf(v) < 0)
			return VERSION_1_0_4;
		if (v == VERSION_AUTO)
			return VERSION_1_0_4;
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

	/** doTween* / noteTween* 默认 ease 字符串。0.6.3/0.7.3 旧版无默认值（必填），1.0.4 是 'linear'。 */
	public static function defaultEase():String
	{
		return switch (resolveVersion())
		{
			case VERSION_0_6_3, VERSION_0_7_3: null;
			default: 'linear';
		};
	}

	/**
	 * 在 doTween* / noteTween* 函数入口处调用，把 null ease 解析为当前兼容版本下的默认值；
	 * 若默认值仍为 null（0.6.3/0.7.3 模式下未传 ease），最终回落到 'linear'，
	 * 以保持运行时可行性（旧版无默认但脚本通常都会传值）。
	 */
	public static function resolveEase(?ease:String):String
	{
		if (ease != null) return ease;
		var def:String = defaultEase();
		return def != null ? def : 'linear';
	}

	/** makeAnimatedLuaSprite / makeLuaSprite 默认 spriteType。0.6.3/0.7.3 是 'sparrow'，1.0.4 是 'auto'。 */
	public static function defaultSpriteType():String
	{
		return switch (resolveVersion())
		{
			case VERSION_0_6_3, VERSION_0_7_3: 'sparrow';
			default: 'auto';
		};
	}

	/** setHealth 默认 value。0.6.3 是 0，0.7.3/1.0.4 是 1。 */
	public static function defaultHealth():Float
	{
		return resolveVersion() == VERSION_0_6_3 ? 0 : 1;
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
			case VERSION_0_6_3, VERSION_0_7_3: null;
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

	/** 是否为旧版 PE 兼容模式（0.6.3 / 0.7.3）。该模式下引擎 tween 会额外写入 PlayState.modchartTweens，以复现旧版语义。 */
	public static function isLegacy():Bool
	{
		return resolveVersion() == VERSION_0_6_3 || resolveVersion() == VERSION_0_7_3;
	}
}

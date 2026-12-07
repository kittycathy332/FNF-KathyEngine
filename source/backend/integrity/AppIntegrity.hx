package backend.integrity;

#if android
import lime._internal.backend.android.JNICache;

/**
 * Android 专属：启动时读取安装包的包名、签名证书与（可选）APK 文件哈希，并与发布版期望值比对。
 *
 * 原理：Android 在安装时已按签名校验整包，所以「包体内容被改」在常规情况下
 * 等价于「签名证书变了」；包名则直接来自 Context.getPackageName()。
 * 结果按进程缓存一次，Main 在建 FlxGame 前调用，决定是否先进入提示界面。
 */
class AppIntegrity
{
	static var cached:IntegrityResult = null;

	public static function check():IntegrityResult
	{
		if (cached != null)
			return cached;

		#if debug
		if (!AppIntegrityConstants.CHECK_IN_DEBUG)
		{
			// debug 包默认用系统调试签名，与发布证书不同，直接跳过以免每次调试都弹窗
			cached = {
				ok: true,
				issues: [],
				packageName: '',
				certSha256: '',
				apkSha256: '',
				debuggable: false,
				installer: ''
			};
			return cached;
		}
		#end

		var pkg:String = '';
		var cert:String = '';
		var apk:String = '';
		var debuggable:Bool = false;
		var installer:String = '';

		try
		{
			var expectedApk:String = AppIntegrityConstants.EXPECTED_APK_SHA256;
			var computeApkHash:Bool = (expectedApk != null && expectedApk.length > 0);
			var raw:String = JNICache.createStaticMethod('com/kathyengine/mobile/MobileBridge', 'getIntegritySnapshot',
				'(Z)Ljava/lang/String;')(computeApkHash);
			if (raw != null)
			{
				var parts:Array<String> = raw.split('\n');
				pkg = parts.length > 0 ? parts[0] : '';
				cert = parts.length > 1 ? parts[1] : '';
				apk = parts.length > 2 ? parts[2] : '';
				debuggable = parts.length > 3 && parts[3] == '1';
				installer = parts.length > 4 ? parts[4] : '';
			}
		}
		catch (e:Dynamic)
		{
			// 读不到原生信息时不误报：只记录，界面仍可正常启动
			trace('[AppIntegrity] 无法读取原生完整性信息: ' + Std.string(e));
		}

		var issues:Array<IntegrityIssue> = [];

		var expectedPkg:String = AppIntegrityConstants.EXPECTED_PACKAGE_NAME;
		if (expectedPkg != null && expectedPkg.length > 0 && pkg != expectedPkg)
			issues.push({ key: 'integrity_package', params: [pkg, expectedPkg] });

		var expectedCert:String = AppIntegrityConstants.EXPECTED_CERT_SHA256;
		if (expectedCert != null && expectedCert.length > 0 && cert.toUpperCase() != expectedCert.toUpperCase())
			issues.push({ key: 'integrity_cert', params: [] });

		var expectedApkHash:String = AppIntegrityConstants.EXPECTED_APK_SHA256;
		if (expectedApkHash != null && expectedApkHash.length > 0)
		{
			if (apk.length == 0)
				issues.push({ key: 'integrity_apk_unreadable', params: [] });
			else if (apk.toUpperCase() != expectedApkHash.toUpperCase())
				issues.push({ key: 'integrity_apk', params: [] });
		}

		cached = {
			ok: issues.length == 0,
			issues: issues,
			packageName: pkg,
			certSha256: cert,
			apkSha256: apk,
			debuggable: debuggable,
			installer: installer
		};
		return cached;
	}

	/** 便于日志/调试输出的一行摘要。 */
	public static function summary(r:IntegrityResult):String
	{
		if (r == null)
			return 'null';
		return 'pkg=${r.packageName} cert=${r.certSha256} apk=${r.apkSha256} debug=${r.debuggable} installer=${r.installer}';
	}
}
#end

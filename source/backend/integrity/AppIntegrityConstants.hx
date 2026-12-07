package backend.integrity;

#if android
/**
 * 应用完整性校验的期望值。
 *
 * 由 tools/integrity/gen_app_integrity.py 生成；每次发布新 APK 后重新生成并重新编译。
 * 三个值均为空时对应检测项自动跳过。
 */
class AppIntegrityConstants
{
	/** 发布版本的应用 ID，必须与 Project.xml 的 packageName 一致。 */
	public static inline var EXPECTED_PACKAGE_NAME:String = 'com.kittycathy.kathyengine';

	/** debug 构建是否也执行检测（默认关闭：debug 包用系统调试签名，必然与发布证书不同）。 */
	public static inline var CHECK_IN_DEBUG:Bool = false;

	/** 发布签名证书的 SHA-256（不含冒号，大写）。 */
	public static inline var EXPECTED_CERT_SHA256:String = 'C60160598C765AE2702F36E706A6214360A897038B087375C6A6520EF181A867';

	/**
	 * 发布 APK 的整体 SHA-256。
	 * 留空 = 不做 APK 文件哈希校验（推荐：Android 安装时已按签名校验整包，
	 * 签名证书校验已覆盖常规重打包；哈希校验只额外防「同签名私钥重打包」）。
	 */
	public static inline var EXPECTED_APK_SHA256:String = '';
}
#end

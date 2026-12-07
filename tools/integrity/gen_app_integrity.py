#!/usr/bin/env python3
"""Generate source/backend/integrity/AppIntegrityConstants.hx from a signed APK and/or the release keystore.

Usage:
    python tools/integrity/gen_app_integrity.py [path/to/release.apk] [options]

Options:
    --keystore PATH   release keystore (default: key.keystore at project root)
    --alias NAME      key alias (default: psychport)
    --storepass PASS  keystore password (default: psychengine, matches Project.xml)
    --keytool PATH    keytool executable (default: $JAVA_HOME/bin/keytool or keytool on PATH)
    --output PATH     output Haxe file (default: source/backend/integrity/AppIntegrityConstants.hx)

Notes:
  * The signing-certificate fingerprint is read from the APK when possible
    (`keytool -printcert -jarfile`). That only works for v1 (JAR) signed APKs;
    for v2/v3-only APKs it falls back to the keystore.
  * EXPECTED_APK_SHA256 is left empty when no APK is supplied. Filling it in
    enables whole-APK verification at startup, at the cost of hashing the file
    on every launch and needing a regeneration after every release build.
"""

import argparse
import hashlib
import os
import re
import shutil
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def find_keytool(explicit):
    if explicit:
        return explicit
    candidates = []
    java_home = os.environ.get("JAVA_HOME")
    if java_home:
        candidates.append(java_home)
    # 本机构建用的 JAVA_HOME 记在 .workbuddy/tmp 的 hxml 里，优先复用它
    hxml = os.path.join(ROOT, ".workbuddy", "tmp", "typecheck-android-official.hxml")
    if os.path.isfile(hxml):
        match = re.search(r"^-D\s+JAVA_HOME=(.+)$", open(hxml, encoding="utf-8").read(), re.M)
        if match:
            candidates.append(match.group(1).strip())
    exe = "keytool.exe" if os.name == "nt" else "keytool"
    for home in candidates:
        path = os.path.join(home, "bin", exe)
        if os.path.isfile(path):
            return path
    return shutil.which("keytool")


def run(args):
    proc = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    out = proc.stdout.decode("utf-8", "replace") + "\n" + proc.stderr.decode("utf-8", "replace")
    return proc.returncode, out


def extract_sha256(text):
    match = re.search(r"SHA256:\s*([0-9A-Fa-f:\s]+)", text)
    if not match:
        return ""
    return re.sub(r"[^0-9A-Fa-f]", "", match.group(1)).upper()


def cert_from_apk(keytool, apk):
    if not keytool:
        return ""
    code, out = run([keytool, "-printcert", "-jarfile", apk])
    if code != 0:
        return ""
    return extract_sha256(out)


def cert_from_keystore(keytool, keystore, alias, storepass):
    if not keytool or not os.path.isfile(keystore):
        return ""
    code, out = run([
        keytool, "-list", "-v", "-keystore", keystore,
        "-storepass", storepass, "-alias", alias,
    ])
    if code != 0:
        return ""
    return extract_sha256(out)


def apk_sha256(apk):
    digest = hashlib.sha256()
    with open(apk, "rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest().upper()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("apk", nargs="?", default=None)
    parser.add_argument("--keystore", default=os.path.join(ROOT, "key.keystore"))
    parser.add_argument("--alias", default="psychport")
    parser.add_argument("--storepass", default="psychengine")
    parser.add_argument("--keytool", default=None)
    parser.add_argument("--output", default=os.path.join(ROOT, "source", "backend", "integrity", "AppIntegrityConstants.hx"))
    args = parser.parse_args()

    keytool = find_keytool(args.keytool)
    apk = os.path.abspath(args.apk) if args.apk else None

    cert = ""
    if apk and os.path.isfile(apk):
        cert = cert_from_apk(keytool, apk)
        if not cert:
            print("[warn] cannot read certificate from APK (v2/v3-only signing); using keystore", file=sys.stderr)
    if not cert:
        cert = cert_from_keystore(keytool, args.keystore, args.alias, args.storepass)
    if not cert:
        print("[error] could not determine signing certificate SHA-256", file=sys.stderr)
        return 1

    apk_hash = apk_sha256(apk) if apk and os.path.isfile(apk) else ""

    package_name = "com.kittycathy.kathyengine"
    project_xml = os.path.join(ROOT, "Project.xml")
    if os.path.isfile(project_xml):
        match = re.search(r'<app[^>]*packageName="([^"]+)"', open(project_xml, encoding="utf-8").read())
        if match:
            package_name = match.group(1)

    content = f'''package backend.integrity;

#if android
/**
 * 应用完整性校验的期望值。
 *
 * 由 tools/integrity/gen_app_integrity.py 生成；每次发布新 APK 后重新生成并重新编译。
 * 三个值均为空时对应检测项自动跳过。
 */
class AppIntegrityConstants
{{
	/** 发布版本的应用 ID，必须与 Project.xml 的 packageName 一致。 */
	public static inline var EXPECTED_PACKAGE_NAME:String = '{package_name}';

	/** debug 构建是否也执行检测（默认关闭：debug 包用系统调试签名，必然与发布证书不同）。 */
	public static inline var CHECK_IN_DEBUG:Bool = false;

	/** 发布签名证书的 SHA-256（不含冒号，大写）。 */
	public static inline var EXPECTED_CERT_SHA256:String = '{cert}';

	/**
	 * 发布 APK 的整体 SHA-256。
	 * 留空 = 不做 APK 文件哈希校验（推荐：Android 安装时已按签名校验整包，
	 * 签名证书校验已覆盖常规重打包；哈希校验只额外防「同签名私钥重打包」）。
	 */
	public static inline var EXPECTED_APK_SHA256:String = '{apk_hash}';
}}
#end
'''
    os.makedirs(os.path.dirname(args.output), exist_ok=True)
    with open(args.output, "w", encoding="utf-8", newline="\n") as handle:
        handle.write(content)

    print(f"packageName = {package_name}")
    print(f"certificate = {cert}")
    print(f"apk sha256  = {apk_hash or '(skipped)'}")
    print(f"written to  = {args.output}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

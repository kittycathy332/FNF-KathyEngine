package backend.integrity;

#if android
/** AppIntegrity.check() 的结果。issues 由界面层再用 Language.get 翻译。 */
typedef IntegrityResult = {
	var ok:Bool;
	var issues:Array<IntegrityIssue>;
	var packageName:String;
	var certSha256:String;
	var apkSha256:String;
	var debuggable:Bool;
	var installer:String;
}
#end

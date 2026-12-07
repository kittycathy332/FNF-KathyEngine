package backend.integrity;

#if android
/** 一条待翻译的完整性提示（key 对应语言包，params 是占位符参数）。 */
typedef IntegrityIssue = {
	var key:String;
	var params:Array<String>;
}
#end

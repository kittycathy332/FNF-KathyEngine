package psychlua.compat;

using StringTools;

#if sys
import sys.FileSystem;
import sys.io.File;
#end

/**
 * Evidence-based Psych Engine version detection, shared by automatic compatibility mode.
 *
 * Every piece of evidence narrows a 3-bit mask (0.6.3 / 0.7.3 / 1.0.4). The masks come from
 * CompatData (generated from the three official Psych source trees), plus three structural
 * checks that API names cannot express:
 *   - healthBar.<member> that only exists on flixel.ui.FlxBar  -> 0.6.3
 *   - healthBar.<member> that only exists on objects.Bar      -> 0.7.3+
 *   - a chart whose original format is psych_v1*              -> 1.0.4
 *   - a .hx/.hscript file (0.6.3 only had the runHaxeCode interpreter) -> 0.7.3+
 *
 * The scanner is intentionally engine-independent so it can be compiled and exercised by
 * tests without the whole game. File-system scanning is skipped on non-sys targets.
 *
 * Design follows the SeiunEngine 0.6.3/0.7.3/1.0.4 compatibility work (Apache-2.0) and its
 * YukiEngine port; this implementation reuses KathyEngine's generated CompatData masks and
 * adds the extra structural evidence (FlxBar members, .hx files, raw chart format).
 */
typedef CompatEvidence = {
	var mask:Int;
	var hasEvidence:Bool;
	var scripts:Int;
	var sawHScript:Bool;
	var truncated:Bool;
}

typedef TextEvidence = {
	var mask:Int;
	var hasEvidence:Bool;
}

class CompatDetect
{
	public static inline var MASK_063:Int = 1;
	public static inline var MASK_073:Int = 2;
	public static inline var MASK_104:Int = 4;
	public static inline var MASK_ALL:Int = 7;

	public static inline var MAX_FILES:Int = 320;
	public static inline var MAX_DEPTH:Int = 5;
	public static inline var MAX_FILE_BYTES:Int = 384 * 1024;
	public static inline var MAX_TOTAL_BYTES:Int = 6 * 1024 * 1024;

	static final SCRIPT_EXTS:Array<String> = ['.lua', '.hx', '.hscript', '.hsc', '.hxs'];
	static final SKIP_DIRS:Array<String> = ['images', 'sounds', 'music', 'songs', 'fonts', 'videos', 'shaders', '.git'];

	// objects.Bar members that are absent from flixel.ui.FlxBar (0.7.3 and 1.0.4 share Bar).
	// Shared members (percent / barWidth / barHeight / updateBar) are deliberately excluded.
	static final BAR_073:Array<String> = [
		'leftBar', 'rightBar', 'bg', 'valueFunction', 'bounds', 'leftToRight', 'barCenter',
		'barOffset', 'enabled', 'setBounds', 'setColors', 'regenerateClips'
	];
	static final BAR_063:Array<String> = [
		'min', 'max', 'range', 'value', 'numDivisions',
		'createFilledBar', 'createColoredFilledBar', 'createColoredEmptyBar',
		'createGradientBar', 'createGradientEmptyBar', 'createGradientFilledBar',
		'createImageBar', 'createImageEmptyBar', 'createImageFilledBar',
		'setRange', 'setCallbacks', 'setParent', 'trackParent', 'stopTrackingParent',
		'fillDirection', 'parentVariable', 'frontFrames', 'backFrames', 'parent',
		'killOnEmpty', 'fixedPosition', 'pxPerPercent', 'pct', 'positionOffset',
		'filledCallback', 'emptyCallback', 'updateEmptyBar', 'updateFilledBar'
	];

	static var _bar073:Map<String, Bool> = toSet(BAR_073);
	static var _bar063:Map<String, Bool> = toSet(BAR_063);
	static var _truncated:Bool = false;

	static function toSet(names:Array<String>):Map<String, Bool>
	{
		var out:Map<String, Bool> = new Map();
		for (name in names) out.set(name, true);
		return out;
	}

	public static function maskForVersion(version:String):Int
	{
		return switch (version)
		{
			case '0.6.3': MASK_063;
			case '0.7.3': MASK_073;
			case '1.0.4': MASK_104;
			default: 0;
		}
	}

	/** Highest version left in an evidence mask; native engines keep their newest possible version. */
	public static function versionForMask(mask:Int):String
	{
		if ((mask & MASK_104) != 0) return '1.0.4';
		if ((mask & MASK_073) != 0) return '0.7.3';
		if ((mask & MASK_063) != 0) return '0.6.3';
		return null;
	}

	/**
	 * Availability of one Psych callback in the three official versions.
	 * Returns -1 for a Kathy-only / LE-only / unknown name, otherwise a mask (possibly 7 for all).
	 */
	public static function psychApiMask(name:String, ?isHook:Bool = false):Int
	{
		var raw:String = isHook ? CompatData.HOOK_MASK.get(name) : CompatData.FUNC_MASK.get(name);
		if (raw == null) return -1;
		var out:Int = 0;
		// Mask columns: kathy, 1.0.4, 0.7.3, 0.6.3, le
		if (raw.charAt(3) == '1') out |= MASK_063;
		if (raw.charAt(2) == '1') out |= MASK_073;
		if (raw.charAt(1) == '1') out |= MASK_104;
		return out == 0 ? -1 : out;
	}

	/** A chart is 1.0.4 only when the file itself originally said psych_v1*, not after an upgrade. */
	public static function chartConstraint(format:String):Int
	{
		if (format == null) return MASK_ALL;
		if (format == 'psych_v1_convert') return MASK_ALL;
		return StringTools.startsWith(format, 'psych_v1') ? MASK_104 : MASK_ALL;
	}

	/** healthBar member evidence; 7 means nothing conclusive was found. */
	public static function barConstraint(src:String):Int
	{
		if (src == null) return MASK_ALL;
		var out:Int = MASK_ALL;
		var needle:String = 'healthBar.';
		var at:Int = src.indexOf(needle);
		while (at >= 0)
		{
			var before:Bool = at == 0 || !isIdentPart(src.charCodeAt(at - 1));
			var start:Int = at + needle.length;
			var end:Int = start;
			while (end < src.length && isIdentPart(src.charCodeAt(end))) end++;
			if (before && end > start)
			{
				var member:String = src.substring(start, end);
				if (_bar073.exists(member)) out &= MASK_073 | MASK_104;
				else if (_bar063.exists(member)) out &= MASK_063;
			}
			at = src.indexOf(needle, at + needle.length);
		}
		return out;
	}

	/**
	 * Strip comments and, optionally, string literals. For path-style checks (healthBar.*) strings
	 * must be kept, because getProperty('healthBar.fillDirection') lives inside a string literal.
	 */
	public static function stripSource(src:String, dropStrings:Bool = true):String
	{
		if (src == null) return '';
		var out:StringBuf = new StringBuf();
		var i:Int = 0;
		var n:Int = src.length;
		while (i < n)
		{
			var c:String = src.charAt(i);
			var c2:String = i + 1 < n ? src.charAt(i + 1) : '';

			if (c == '-' && c2 == '-')
			{
				var j:Int = i + 2;
				if (j < n && src.charAt(j) == '[')
				{
					var eq:Int = 0;
					j++;
					while (j < n && src.charAt(j) == '=') { eq++; j++; }
					if (j < n && src.charAt(j) == '[')
					{
						j++;
						var close:String = ']';
						for (k in 0...eq) close += '=';
						close += ']';
						var idx:Int = src.indexOf(close, j);
						if (idx < 0) idx = n;
						addNewlines(out, src.substring(i, idx));
						i = idx + close.length;
						continue;
					}
				}
				while (i < n && src.charAt(i) != '\n') i++;
				out.add('\n');
				continue;
			}

			if (c == '/' && c2 == '/')
			{
				while (i < n && src.charAt(i) != '\n') i++;
				out.add('\n');
				continue;
			}

			if (c == '/' && c2 == '*')
			{
				var idx:Int = src.indexOf('*/', i + 2);
				if (idx < 0) idx = n;
				addNewlines(out, src.substring(i, idx));
				i = idx + 2;
				continue;
			}

			if (c == '"' || c == '\'')
			{
				var quote:String = c;
				var start:Int = i;
				i++;
				while (i < n)
				{
					var d:String = src.charAt(i);
					if (d == '\\') { i += 2; continue; }
					if (d == quote) { i++; break; }
					if (d == '\n') break;
					i++;
				}
				if (dropStrings) out.add(' ');
				else out.add(src.substring(start, i));
				continue;
			}

			if (c == '[' && c2 == '[')
			{
				var start:Int = i;
				var idx:Int = src.indexOf(']]', i + 2);
				if (idx < 0) idx = n;
				i = idx + 2;
				if (dropStrings) out.add(' ');
				else out.add(src.substring(start, i));
				continue;
			}

			out.add(c);
			i++;
		}
		return out.toString();
	}

	static function addNewlines(out:StringBuf, segment:String):Void
	{
		if (segment == null) return;
		var count:Int = 0;
		for (i in 0...segment.length) if (segment.charAt(i) == '\n') count++;
		for (i in 0...count) out.add('\n');
	}

	/** Global function calls: name( but not obj.name(, obj:name( or function name(. */
	public static function extractCalls(src:String):Map<String, Bool>
	{
		var out:Map<String, Bool> = new Map();
		if (src == null) return out;
		var n:Int = src.length;
		var i:Int = 0;
		while (i < n)
		{
			if (!isIdentStart(src.charCodeAt(i))) { i++; continue; }
			var start:Int = i;
			while (i < n && isIdentPart(src.charCodeAt(i))) i++;
			var id:String = src.substring(start, i);
			if (id.length > 64) continue;
			var k:Int = i;
			while (k < n && isSpace(src.charCodeAt(k))) k++;
			if (k >= n || src.charCodeAt(k) != 40) continue;
			var p:Int = start - 1;
			while (p >= 0 && isSpace(src.charCodeAt(p))) p--;
			if (p >= 0)
			{
				var pc:String = src.charAt(p);
				if (pc == '.' || pc == ':') continue;
			}
			if (prevWord(src, start) == 'function') continue;
			out.set(id, true);
		}
		return out;
	}

	/** Function definitions, used only to recognize version-specific hook names. */
	public static function extractDefinitions(src:String):Map<String, Bool>
	{
		var out:Map<String, Bool> = new Map();
		if (src == null) return out;
		var i:Int = 0;
		while ((i = src.indexOf('function', i)) >= 0)
		{
			i += 'function'.length;
			var j:Int = i;
			while (j < src.length && isSpace(src.charCodeAt(j))) j++;
			var name:String = readIdent(src, j);
			if (name != '') out.set(name, true);
		}
		var k:Int = 0;
		while ((k = src.indexOf('= function', k)) >= 0)
		{
			var e:Int = k - 1;
			while (e >= 0 && isSpace(src.charCodeAt(e))) e--;
			var s:Int = e;
			while (s >= 0 && isIdentPart(src.charCodeAt(s))) s--;
			if (e >= 0)
			{
				var nm:String = src.substring(s + 1, e + 1);
				if (nm != '') out.set(nm, true);
			}
			k += '= function'.length;
		}
		return out;
	}

	/** Apply all evidence found in one source file to a running mask. */
	public static function inspectSource(mask:Int, hasEvidence:Bool, text:String, isHx:Bool):TextEvidence
	{
		if (isHx)
		{
			// 0.6.3 had no .hx script loader (only the runHaxeCode interpreter).
			mask &= MASK_073 | MASK_104;
			hasEvidence = true;
		}

		var barMask:Int = barConstraint(stripSource(text, false));
		if (barMask != MASK_ALL)
		{
			mask &= barMask;
			hasEvidence = true;
		}

		var clean:String = stripSource(text, true);
		var calls:Map<String, Bool> = extractCalls(clean);
		for (name in calls.keys())
		{
			var m:Int = psychApiMask(name, false);
			if (m > 0 && m != MASK_ALL)
			{
				mask &= m;
				hasEvidence = true;
			}
		}
		var defs:Map<String, Bool> = extractDefinitions(clean);
		for (name in defs.keys())
		{
			var m:Int = psychApiMask(name, true);
			if (m > 0 && m != MASK_ALL)
			{
				mask &= m;
				hasEvidence = true;
			}
		}

		return {mask: mask, hasEvidence: hasEvidence};
	}

	/**
	 * Scan one mod folder. Returns null when the folder cannot be resolved; otherwise the
	 * intersection of every piece of evidence. mask == 0 means the evidence contradicts itself.
	 */
	public static function scanFolder(root:String, ?chartFormat:String):CompatEvidence
	{
		if (root == null || root.length == 0) return null;
		var mask:Int = MASK_ALL;
		var hasEvidence:Bool = false;
		var scripts:Int = 0;
		var sawHScript:Bool = false;
		_truncated = false;
		var files:Array<String> = [];
		#if sys
		if (!FileSystem.exists(root) || !FileSystem.isDirectory(root)) return null;
		collectFiles(root, 0, files);
		#end

		var budget:Int = MAX_TOTAL_BYTES;
		for (path in files)
		{
			var lower:String = path.toLowerCase();
			var isHx:Bool = !lower.endsWith('.lua');
			if (isHx) sawHScript = true;
			var text:String = readLimited(path, MAX_FILE_BYTES);
			if (text == null)
			{
				_truncated = true;
				continue;
			}
			budget -= text.length;
			if (budget <= 0) _truncated = true;
			scripts++;
			var res:TextEvidence = inspectSource(mask, hasEvidence, text, isHx);
			mask = res.mask;
			hasEvidence = res.hasEvidence;
			if (budget <= 0) break;
		}

		var chartMask:Int = chartConstraint(chartFormat);
		if (chartMask != MASK_ALL)
		{
			mask &= chartMask;
			hasEvidence = true;
		}

		return {
			mask: mask,
			hasEvidence: hasEvidence,
			scripts: scripts,
			sawHScript: sawHScript,
			truncated: _truncated
		};
	}

	#if sys
	static function collectFiles(dir:String, depth:Int, out:Array<String>):Void
	{
		if (depth > MAX_DEPTH || out.length >= MAX_FILES) return;
		var names:Array<String> = null;
		try
		{
			if (!FileSystem.exists(dir) || !FileSystem.isDirectory(dir)) return;
			names = FileSystem.readDirectory(dir);
		}
		catch (e:Dynamic) return;
		if (names == null) return;
		for (name in names)
		{
			var full:String = (dir.endsWith('/') || dir.endsWith('\\')) ? dir + name : dir + '/' + name;
			var isDir:Bool = false;
			try isDir = FileSystem.isDirectory(full) catch (e:Dynamic) {}
			if (isDir)
			{
				var lower:String = name.toLowerCase();
				if (SKIP_DIRS.indexOf(lower) >= 0) continue;
				collectFiles(full, depth + 1, out);
			}
			else if (isScriptFile(name))
			{
				out.push(full);
				if (out.length >= MAX_FILES)
				{
					_truncated = true;
					return;
				}
			}
		}
	}

	static function readLimited(path:String, maxBytes:Int):String
	{
		try
		{
			var size:Int = maxBytes;
			try size = FileSystem.stat(path).size catch (e:Dynamic) {}
			if (size <= 0) return '';
			if (size > maxBytes) size = maxBytes;
			var input = File.read(path);
			var bytes:haxe.io.Bytes = input.read(size);
			input.close();
			if (bytes == null || bytes.length == 0) return '';
			return bytes.toString();
		}
		catch (e:Dynamic) return null;
	}
	#end

	static function isScriptFile(name:String):Bool
	{
		var lower:String = name.toLowerCase();
		for (ext in SCRIPT_EXTS) if (lower.endsWith(ext)) return true;
		return false;
	}

	static function prevWord(src:String, pos:Int):String
	{
		var p:Int = pos - 1;
		while (p >= 0 && isSpace(src.charCodeAt(p))) p--;
		var end:Int = p + 1;
		while (p >= 0 && isIdentPart(src.charCodeAt(p))) p--;
		var start:Int = p + 1;
		if (end <= start) return '';
		return src.substring(start, end);
	}

	static function readIdent(src:String, from:Int):String
	{
		if (from >= src.length || !isIdentStart(src.charCodeAt(from))) return '';
		var j:Int = from + 1;
		while (j < src.length && isIdentPart(src.charCodeAt(j))) j++;
		return src.substring(from, j);
	}

	static inline function isIdentStart(c:Int):Bool
		return (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || c == 95;

	static inline function isIdentPart(c:Int):Bool
		return (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || (c >= 48 && c <= 57) || c == 95;

	static inline function isSpace(c:Int):Bool
		return c == 32 || c == 9 || c == 10 || c == 13;
}

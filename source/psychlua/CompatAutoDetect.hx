package psychlua;

import psychlua.compat.CompatDetect;
import psychlua.compat.CompatDetect.CompatEvidence;

/**
 * Runtime state for automatic Psych version detection.
 *
 * Priority when luaCompatVersion is 'auto': song-level evidence (mod + chart) > mod-level
 * evidence > native 1.0.4. A manual 0.6.3 / 0.7.3 / 1.0.4 choice always wins; detection is
 * only consulted in auto mode. Verdicts are cached per mod folder and never saved.
 *
 * The heavy lifting (text parsing, CompatData masks, file walking) lives in
 * psychlua.compat.CompatDetect, which has no engine dependencies and is covered by tests.
 * Design follows SeiunEngine / YukiEngine auto-detection (Apache-2.0), adapted to Kathy's native
 * 1.0.4 resolution and its existing LuaCompatRouter.
 */
class CompatAutoDetect
{
	static var _cache:Map<String, CompatEvidence> = new Map();
	static var _modFolder:String = null;
	static var _modEvidence:CompatEvidence = null;
	static var _initialized:Bool = false;
	static var _songEffect:String = null;
	static var _songSource:String = '';
	static var _conflict:Bool = false;

	static function modFolderNow():String
	{
		#if MODS_ALLOWED
		var folder:String = backend.Mods.currentModDirectory;
		return folder == null ? '' : folder;
		#else
		return '';
		#end
	}

	static function modRoot(folder:String):String
	{
		#if (sys && MODS_ALLOWED)
		try return backend.Paths.mods(folder) catch (e:Dynamic) return null;
		#else
		return null;
		#end
	}

	/** Rescan when the selected mod changed; cheap when it did not. */
	public static function ensureMod():Void
	{
		var folder:String = modFolderNow();
		if (_initialized && folder == _modFolder) return;
		enterMod(folder);
	}

	/** Force a scan for one mod folder (empty = vanilla/global scripts only). */
	public static function enterMod(folder:String):Void
	{
		if (folder == null) folder = '';
		if (folder != _modFolder)
		{
			_songEffect = null;
			_songSource = '';
			_conflict = false;
		}
		_modFolder = folder;
		_initialized = true;
		_modEvidence = null;
		if (folder.length == 0) return;

		var ev:CompatEvidence = _cache.get(folder);
		if (ev == null)
		{
			var root:String = modRoot(folder);
			if (root == null || root.length == 0) return;
			ev = CompatDetect.scanFolder(root);
			if (ev == null) return; // path not ready yet: retry on the next call
			_cache.set(folder, ev);
		}
		_modEvidence = ev;
	}

	/**
	 * Called once when a song starts, before scripts are built. Intersects the cached mod evidence
	 * with the chart's original format (psych_v1* is written only by 1.0.4).
	 */
	public static function enterSong(?chartFormat:String):Void
	{
		ensureMod();
		_conflict = false;
		_songEffect = null;
		_songSource = '';

		var hasMod:Bool = _modEvidence != null && _modEvidence.hasEvidence && _modEvidence.mask != 0;
		var mask:Int = CompatDetect.MASK_ALL;
		var hasEvidence:Bool = false;
		var fromChart:Bool = false;
		if (hasMod)
		{
			mask = _modEvidence.mask;
			hasEvidence = true;
		}

		var chartMask:Int = CompatDetect.chartConstraint(chartFormat);
		if (chartMask != CompatDetect.MASK_ALL)
		{
			mask &= chartMask;
			hasEvidence = true;
			fromChart = true;
		}

		if (!hasEvidence) return;
		if (mask == 0)
		{
			// Contradictory evidence: do not guess a new version. Fall back to the mod-level
			// verdict when it is sound, otherwise to the native default.
			_conflict = true;
			_songEffect = hasMod ? CompatDetect.versionForMask(_modEvidence.mask) : null;
			_songSource = hasMod ? 'mod' : '';
			return;
		}

		_songEffect = CompatDetect.versionForMask(mask);
		_songSource = (hasMod && fromChart) ? 'modsong' : (fromChart ? 'song' : 'mod');
	}

	/** Leaving a song drops only the song-level overlay; the mod verdict stays cached. */
	public static function leaveSong():Void
	{
		_songEffect = null;
		_songSource = '';
		_conflict = false;
	}

	/** Drop cached verdicts after a settings change or when mod files were edited. */
	public static function invalidate(?folder:String):Void
	{
		if (folder == null) _cache.clear();
		else _cache.remove(folder);
		if (folder == null || folder == _modFolder)
		{
			_initialized = false;
			_modFolder = null;
			_modEvidence = null;
			_songEffect = null;
			_songSource = '';
			_conflict = false;
		}
	}

	/** Efficient version for the active auto context, or null when there is no evidence. */
	public static function effectiveVersion():String
	{
		ensureMod();
		if (_songEffect != null) return _songEffect;
		if (_songSource == '')
		{
			if (_modEvidence != null && _modEvidence.hasEvidence && _modEvidence.mask != 0)
				return CompatDetect.versionForMask(_modEvidence.mask);
		}
		return null;
	}

	/** 'mod' / 'song' / 'modsong' / '' / 'conflict' -- for the options status line. */
	public static function source():String
	{
		ensureMod();
		if (hasConflict()) return 'conflict';
		if (_songSource != '') return _songSource;
		if (_modEvidence != null && _modEvidence.hasEvidence && _modEvidence.mask != 0) return 'mod';
		return '';
	}

	public static function hasConflict():Bool
	{
		return _conflict || (_modEvidence != null && _modEvidence.hasEvidence && _modEvidence.mask == 0);
	}

	/** One-line diagnostics for logs / the options menu. */
	public static function describe():String
	{
		ensureMod();
		if (_modEvidence == null) return 'no evidence';
		if (!_modEvidence.hasEvidence) return 'no evidence (' + _modEvidence.scripts + ' scripts)';
		if (_conflict) return 'CONFLICT';
		return CompatDetect.versionForMask(_modEvidence.mask) + ' (' + _modEvidence.scripts + ' scripts'
			+ (_modEvidence.sawHScript ? ', has .hx' : '') + (_modEvidence.truncated ? ', truncated' : '') + ')';
	}
}

package psychlua;

import objects.Bar;
import flixel.math.FlxPoint;
import flixel.util.FlxColor;
import states.PlayState;
import psychlua.compat.BarMath;

/**
 * Psych Engine 0.6.3 compatibility helpers.
 *
 * The big class difference in 0.6.3 is PlayState.healthBar: it is a flixel.ui.FlxBar there,
 * while 0.7.3 and 1.0.4 both use objects.Bar. The two classes only share percent /
 * barWidth / barHeight / updateBar, so a 0.6.3 script touching FlxBar-only members such as
 * value, fillDirection or numDivisions used to hit an Invalid field error inside reflection
 * and take the whole script down. This class maps those reads/writes onto objects.Bar.
 *
 * Unmappable members degrade to the 0.6.3 default on read / a one-time warning on write,
 * never to a hard error. Methods like createFilledBar are not emulated: they were never
 * callable through 0.6.3's own Lua callback surface either.
 *
 * 0.6.3's changePresence is restored in LegacyScriptFunctions; the version global and the
 * complete Lua API filtering live in LuaCompatRouter. HScript direct field access to a
 * legacy FlxBar type is outside this layer on purpose (see the report's trade-offs).
 *
 * The property mapping follows SeiunEngine / YukiEngine's Compat063 (Apache-2.0), extended
 * here to match every objects.Bar through LuaUtils' shared reflection helpers.
 */
class Compat063
{
	public static final VERSION:String = '0.6.3';

	static final BAR_MAPPED:Array<String> = [
		'min', 'max', 'range', 'pct', 'value', 'fillDirection', 'pxPerPercent', 'numDivisions'
	];
	static final BAR_FALLBACK:Array<String> = [
		'fixedPosition', 'positionOffset', 'killOnEmpty', 'parent', 'parentVariable',
		'frontFrames', 'backFrames', 'emptyCallback', 'filledCallback',
		'createFilledBar', 'createColoredFilledBar', 'createColoredEmptyBar',
		'createGradientBar', 'createGradientEmptyBar', 'createGradientFilledBar',
		'createImageBar', 'createImageEmptyBar', 'createImageFilledBar',
		'setRange', 'setCallbacks', 'setParent', 'trackParent', 'stopTrackingParent',
		'updateEmptyBar', 'updateFilledBar'
	];
	static final BAR_READONLY:Array<String> = [
		'min', 'max', 'range', 'pct', 'pxPerPercent', 'positionOffset', 'frontFrames', 'backFrames'
	];

	public static inline var FILL_LEFT_TO_RIGHT:Int = 0;
	public static inline var FILL_RIGHT_TO_LEFT:Int = 1;

	static var _mapped:Map<String, Bool> = toSet(BAR_MAPPED);
	static var _fallback:Map<String, Bool> = toSet(BAR_FALLBACK);
	static var _readonly:Map<String, Bool> = toSet(BAR_READONLY);
	static var _warned:Map<String, Bool> = new Map();

	static function toSet(names:Array<String>):Map<String, Bool>
	{
		var out:Map<String, Bool> = new Map();
		for (name in names) out.set(name, true);
		return out;
	}

	/** True only in 0.6.3 mode, for a real objects.Bar, and for a FlxBar-exclusive member. */
	public static function handles(instance:Dynamic, member:String):Bool
	{
		if (member == null || instance == null) return false;
		if (!LuaCompatRouter.is063()) return false;
		if (!Std.isOfType(instance, Bar)) return false;
		return _mapped.exists(member) || _fallback.exists(member);
	}

	public static function get(instance:Dynamic, member:String):Dynamic
	{
		var bar:Bar = cast instance;
		var lo:Float = bar.bounds.min;
		var hi:Float = bar.bounds.max;
		switch (member)
		{
			case 'min': return lo;
			case 'max': return hi;
			case 'range': return hi - lo;
			// FlxBar.pct = range / 100 (how much one percent is worth)
			case 'pct': return (hi - lo) / 100;
			// FlxBar.value is the real 0.6.3 health value; Bar stores only 0..100 percent.
			case 'value': return BarMath.valueAt(lo, hi, bar.percent);
			// Only the two horizontal FlxBarFillDirection values have a Bar counterpart.
			case 'fillDirection': return bar.leftToRight ? FILL_LEFT_TO_RIGHT : FILL_RIGHT_TO_LEFT;
			case 'pxPerPercent': return bar.barWidth / 100;
			// FlxBar divisions are stored on the additive Bar accessor; they do not affect
			// objects.Bar's clipping, but a write/read round-trip behaves like 0.6.3.
			case 'numDivisions': return bar.numDivisions;
			case 'parent': return PlayState.instance;
			case 'parentVariable': return 'health';
			case 'fixedPosition': return true;
			case 'killOnEmpty': return false;
			case 'positionOffset': return new FlxPoint(0, 0);
			case 'emptyCallback', 'filledCallback', 'frontFrames', 'backFrames': return null;
		}
		warnOnce(member, 'read');
		return null;
	}

	public static function set(instance:Dynamic, member:String, value:Dynamic):Void
	{
		var bar:Bar = cast instance;
		switch (member)
		{
			case 'value':
				var lo:Float = bar.bounds.min;
				var hi:Float = bar.bounds.max;
				if (hi <= lo) return;
				bar.percent = BarMath.percentFor(lo, hi, cast value);
			case 'fillDirection':
				var dir:Int = Std.int(cast value);
				if (dir == FILL_LEFT_TO_RIGHT) bar.leftToRight = true;
				else if (dir == FILL_RIGHT_TO_LEFT) bar.leftToRight = false;
				else warnOnce(member, 'write (only the two horizontal directions are supported)');
			case 'numDivisions':
				bar.numDivisions = Std.int(cast value);
			case 'fixedPosition', 'killOnEmpty', 'parent', 'parentVariable',
				'emptyCallback', 'filledCallback':
				// Writable in 0.6.3 but objects.Bar has no counterpart; accept and carry on.
				return;
			case 'frontFrames', 'backFrames':
				warnOnce(member, 'write');
			default:
				warnOnce(member, _readonly.exists(member) ? 'write (also read-only in 0.6.3)' : 'write');
		}
	}

	static function warnOnce(member:String, action:String):Void
	{
		if (_warned.exists(member)) return;
		_warned.set(member, true);
		var message:String = '0.6.3 compat: healthBar is a flixel.ui.FlxBar in 0.6.3 and objects.Bar has no "'
			+ member + '" -- ' + action + ' ignored (reported once per member)';
		#if LUA_ALLOWED
		FunkinLua.luaTrace(message, false, false, FlxColor.YELLOW);
		#else
		trace(message);
		#end
	}
}

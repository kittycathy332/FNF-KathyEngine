package psychlua.compat;

/** Pure numeric conversions shared by the 0.6.3 FlxBar compatibility layer and its tests. */
class BarMath
{
	public static function valueAt(min:Float, max:Float, percent:Float):Float
	{
		if (max <= min) return min;
		var p:Float = percent;
		if (p < 0) p = 0;
		if (p > 100) p = 100;
		return min + (p / 100) * (max - min);
	}

	public static function percentFor(min:Float, max:Float, value:Float):Float
	{
		if (max <= min) return 0;
		var v:Float = value;
		if (v < min) v = min;
		if (v > max) v = max;
		return ((v - min) / (max - min)) * 100;
	}
}

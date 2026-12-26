import psychlua.compat.CompatDetect;
import psychlua.compat.BarMath;

class TestCompatDetect
{
	static var passed:Int = 0;
	static var failed:Int = 0;

	static function check(cond:Bool, label:String):Void
	{
		if (cond) passed++;
		else
		{
			failed++;
			Sys.println('FAIL: ' + label);
		}
	}

	static function eq(actual:Dynamic, expected:Dynamic, label:String):Void
	{
		var ok:Bool = actual == expected;
		if (!ok) label += ' (got ' + actual + ', want ' + expected + ')';
		check(ok, label);
	}

	static function scan(name:String, ?format:String):psychlua.compat.CompatDetect.CompatEvidence
	{
		return CompatDetect.scanFolder('tests/fixtures/mods/' + name, format);
	}

	static function main():Void
	{
		// --- CompatData-backed API evidence ---
		eq(CompatDetect.psychApiMask('changePresence'), 1, 'changePresence is 0.6.3-only');
		eq(CompatDetect.psychApiMask('startTween'), 6, 'startTween exists in 0.7.3 and 1.0.4');
		eq(CompatDetect.psychApiMask('getScore'), 3, 'getScore exists in 0.6.3 and 0.7.3');
		eq(CompatDetect.psychApiMask('setCameraScroll'), 4, 'setCameraScroll is 1.0.4-only');
		eq(CompatDetect.psychApiMask('getProperty'), 7, 'getProperty is common to all three');
		eq(CompatDetect.psychApiMask('getLuaCompatVersion'), -1, 'Kathy-only APIs are never filtered');
		eq(CompatDetect.psychApiMask('goodNoteHitPre', true), 6, 'hook masks are read from HOOK_MASK');
		eq(CompatDetect.psychApiMask('onUpdateScore', true), 7, 'common hooks are not evidence');

		// --- resolution ---
		eq(CompatDetect.versionForMask(6), '1.0.4', 'native 1.0.4 survives 0.7.3+ evidence');
		eq(CompatDetect.versionForMask(3), '0.7.3', 'legacy-only evidence resolves to 0.7.3, not 0.6.3');
		eq(CompatDetect.versionForMask(1), '0.6.3', 'only 0.6.3 evidence resolves to 0.6.3');
		eq(CompatDetect.versionForMask(0), null, 'empty intersection resolves to nothing');

		// --- chart evidence ---
		eq(CompatDetect.chartConstraint('psych_v1'), 4, 'raw psych_v1 chart is 1.0.4');
		eq(CompatDetect.chartConstraint('psych_v1_convert'), 7, 'upgraded old chart is not 1.0.4 evidence');
		eq(CompatDetect.chartConstraint('unknown'), 7, 'unknown chart format is no evidence');
		eq(CompatDetect.chartConstraint(null), 7, 'null chart format is no evidence');

		// --- text handling ---
		var calls = CompatDetect.extractCalls(CompatDetect.stripSource("setProperty('x', 'startTween(1)')\nchangePresence('a')", true));
		check(calls.exists('changePresence'), 'global calls are extracted');
		check(!calls.exists('startTween'), 'a call inside a string literal is not evidence');
		var commented = CompatDetect.stripSource("-- startTween(1)\n--[[ changePresence('x') ]]\nstartTween('a')", true);
		check(CompatDetect.extractCalls(commented).exists('startTween'), 'real call after comments is kept');
		check(!CompatDetect.extractCalls(commented).exists('changePresence'), 'commented call is removed');
		var barSrc = CompatDetect.stripSource("-- setProperty('healthBar.fillDirection', 1)\nsetProperty('healthBar.min', 0)", false);
		eq(CompatDetect.barConstraint(barSrc), 1, 'FlxBar member in a live string is 0.6.3 evidence');
		eq(CompatDetect.barConstraint(CompatDetect.stripSource("setProperty('healthBar.leftBar.color', 'red')", false)), 6, 'Bar member is 0.7.3+ evidence');

		// --- running mask inspection ---
		var r1 = CompatDetect.inspectSource(7, false, "startTween('a'); getScore()", false);
		eq(r1.mask, 2, 'startTween + getScore intersects to 0.7.3');
		check(r1.hasEvidence, 'evidence flag is set');
		var r2 = CompatDetect.inspectSource(7, false, "changePresence('a'); setCameraScroll(1, 2)", false);
		eq(r2.mask, 0, 'contradictory calls intersect to an empty mask');
		var r3 = CompatDetect.inspectSource(7, false, "-- healthBar.fillDirection + startTween(1)\nmakeLuaSprite('a')", false);
		check(!r3.hasEvidence, 'comment-only evidence is ignored');

		// --- fixture folders (scanned through the real file walker) ---
		var e = scan('m063bar');
		eq(e.mask, 1, 'm063bar -> 0.6.3');
		check(e.hasEvidence, 'm063bar has evidence');
		eq(scan('m063fn').mask, 1, 'm063fn -> 0.6.3');
		eq(scan('m073').mask, 6, 'm073 -> 0.7.3 native intersection');
		eq(CompatDetect.versionForMask(scan('m073').mask), '1.0.4', '0.7.3+ evidence keeps native 1.0.4');
		var hx = scan('m073hx');
		eq(hx.mask, 6, 'a .hx mod is at least 0.7.3');
		check(hx.sawHScript, 'sawHScript is recorded');
		eq(scan('m104').mask, 4, 'm104 -> 1.0.4');
		eq(CompatDetect.versionForMask(scan('mlegacy').mask), '0.7.3', 'legacy-only mod resolves to 0.7.3');
		var none = scan('mnone');
		check(!none.hasEvidence && none.mask == 7, 'common APIs alone are not evidence');
		eq(scan('mconflict').mask, 0, 'contradictory fixture gives mask 0');
		eq(scan('mcomments').mask, 1, 'comments are ignored by the file scan');
		eq(scan('m063bar', 'psych_v1').mask, 0, '0.6.3 script + psych_v1 chart conflicts');
		eq(scan('mnone', 'psych_v1').mask, 4, 'psych_v1 chart alone is 1.0.4 evidence');
		eq(scan('missing-folder'), null, 'missing folder returns null (not cached by caller)');

		// --- FlxBar value math ---
		eq(BarMath.valueAt(0, 2, 50), 1.0, '50% of 0..2 is value 1');
		eq(BarMath.valueAt(1, 3, 25), 1.5, '25% of 1..3 is value 1.5');
		eq(BarMath.valueAt(0, 2, -10), 0.0, 'percent clamps low');
		eq(BarMath.valueAt(0, 2, 110), 2.0, 'percent clamps high');
		eq(BarMath.percentFor(0, 2, 1), 50.0, 'value 1 of 0..2 is 50%');
		eq(BarMath.percentFor(2, 2, 2), 0.0, 'degenerate range does not divide by zero');

		Sys.println('CompatDetect tests: ' + passed + ' passed, ' + failed + ' failed');
		if (failed > 0) Sys.exit(1);
	}
}

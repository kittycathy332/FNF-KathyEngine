package objects;

import flixel.math.FlxRect;
import flixel.util.FlxColor;
import openfl.display.BitmapData;
import openfl.geom.Matrix;
import openfl.geom.Rectangle;
import openfl.geom.Point;

class Bar extends FlxSpriteGroup
{
	public var leftBar:FlxSprite;
	public var rightBar:FlxSprite;
	public var bg:FlxSprite;
	public var stripedOverlay:FlxSprite;
	public var valueFunction:Void->Float = null;
	public var percent(default, set):Float = 0;
	public var bounds:Dynamic = {min: 0, max: 1};
	public var leftToRight(default, set):Bool = true;
	public var barCenter(default, null):Float = 0;
	public var showStripes:Bool = false;
	public var stripeWidth:Int = 7;
	public var stripeGap:Int = 12;
	public var stripeAngle:Float = 45;
	public var stripeColor:FlxColor = FlxColor.WHITE;
	public var stripeBaseAlpha:Float = 0.2;

	// you might need to change this if you want to use a custom bar
	public var barWidth(default, set):Int = 1;
	public var barHeight(default, set):Int = 1;
	public var barOffset:FlxPoint = new FlxPoint(3, 3);

	public var useGradient:Bool = false;
	public var gradientLeftColor:FlxColor = FlxColor.WHITE;
	public var gradientRightColor:FlxColor = FlxColor.BLACK;
	var gradientBitmap:BitmapData = null;
	var _legacyNumDivisions:Int = 100;

	// ------------------------------------------------------------------
	// 0.6.3 FlxBar compatibility accessors.
	// In 0.6.3 PlayState.healthBar was a flixel.ui.FlxBar; 0.7.3+ uses this Bar.
	// These names are additive and make HScript / runHaxeCode direct field access work as
	// well as Lua reflection. Lua's 0.6.3 mode maps through psychlua.Compat063 first, so
	// unmappable members still degrade to a warning instead of throwing.
	// ------------------------------------------------------------------
	public var min(get, never):Float;
	public var max(get, never):Float;
	public var range(get, never):Float;
	/** Value represented by one percent of the bar (FlxBar.pct means range / 100). */
	public var pct(get, never):Float;
	/** Real value between min and max (FlxBar.value), backed by percent. */
	public var value(get, set):Float;
	/** FlxBar fill direction index: 0 = left-to-right, 1 = right-to-left. */
	public var fillDirection(get, set):Int;
	public var pxPerPercent(get, never):Float;
	public var numDivisions(get, set):Int;
	inline function get_min():Float return bounds.min;
	inline function get_max():Float return bounds.max;
	inline function get_range():Float return bounds.max - bounds.min;
	inline function get_pct():Float return (bounds.max - bounds.min) / 100;
	inline function get_pxPerPercent():Float return barWidth / 100;
	inline function get_numDivisions():Int return _legacyNumDivisions;
	inline function set_numDivisions(value:Int):Int { _legacyNumDivisions = value > 0 ? value : 100; return value; }
	inline function get_fillDirection():Int return leftToRight ? 0 : 1;
	inline function set_fillDirection(value:Int):Int { if (value == 0) leftToRight = true; else if (value == 1) leftToRight = false; return value; }
	function get_value():Float
	{
		var lo:Float = bounds.min;
		var hi:Float = bounds.max;
		if (hi <= lo) return lo;
		var p:Float = percent;
		if (p < 0) p = 0; else if (p > 100) p = 100;
		return lo + (p / 100) * (hi - lo);
	}
	function set_value(value:Float):Float
	{
		var lo:Float = bounds.min;
		var hi:Float = bounds.max;
		if (hi <= lo) return value;
		var v:Float = value < lo ? lo : (value > hi ? hi : value);
		percent = ((v - lo) / (hi - lo)) * 100;
		return value;
	}
	// ------------------------------------------------------------------
	// end FlxBar compatibility accessors
	// ------------------------------------------------------------------

	public function new(x:Float, y:Float, image:String = 'healthBar', valueFunction:Void->Float = null, boundX:Float = 0, boundY:Float = 1)
	{
		super(x, y);
		
		this.valueFunction = valueFunction;
		setBounds(boundX, boundY);
		
		bg = new FlxSprite().loadGraphic(Paths.image(image));
		bg.antialiasing = ClientPrefs.data.antialiasing;
		barWidth = Std.int(bg.width - 6);
		barHeight = Std.int(bg.height - 6);

		leftBar = new FlxSprite().makeGraphic(Std.int(bg.width), Std.int(bg.height), FlxColor.WHITE);
		leftBar.antialiasing = antialiasing = ClientPrefs.data.antialiasing;

		rightBar = new FlxSprite().makeGraphic(Std.int(bg.width), Std.int(bg.height), FlxColor.WHITE);
		rightBar.color = FlxColor.BLACK;
		rightBar.antialiasing = ClientPrefs.data.antialiasing;

		stripedOverlay = new FlxSprite();
		stripedOverlay.antialiasing = ClientPrefs.data.antialiasing;

		add(leftBar);
		add(rightBar);
		add(stripedOverlay);
		add(bg);
		regenerateClips();
	}

	public var enabled:Bool = true;
	override function update(elapsed:Float) {
		if(!enabled)
		{
			super.update(elapsed);
			return;
		}

		if(valueFunction != null)
		{
			var value:Null<Float> = FlxMath.remapToRange(FlxMath.bound(valueFunction(), bounds.min, bounds.max), bounds.min, bounds.max, 0, 100);
			percent = (value != null ? value : 0);
		}
		else percent = 0;
		super.update(elapsed);
	}

	override function set_alpha(value:Float):Float
	{
		super.set_alpha(value);
		if(stripedOverlay != null)
			stripedOverlay.alpha = stripeBaseAlpha * value;
		return value;
	}

	override function set_visible(Value:Bool):Bool
	{
		var result = super.set_visible(Value);
		if(stripedOverlay != null)
			stripedOverlay.visible = showStripes && Value;
		return result;
	}

	public function setBounds(min:Float, max:Float)
	{
		bounds.min = min;
		bounds.max = max;
	}

	public function setColors(left:FlxColor = null, right:FlxColor = null)
	{
		if (left != null)
			leftBar.color = left;
		if (right != null)
			rightBar.color = right;
	}

	public function setGradientColors(leftColor:FlxColor, rightColor:FlxColor)
	{
		gradientLeftColor = leftColor;
		gradientRightColor = rightColor;
		if (bg != null)
			applyGradient();
	}

	public function applyGradient()
	{
		if (bg == null) return;
		var totalW:Int = Std.int(bg.width);
		var totalH:Int = Std.int(bg.height);
		if (totalW <= 0 || totalH <= 0) return;

		if (gradientBitmap != null)
			gradientBitmap.dispose();
		gradientBitmap = new BitmapData(totalW, totalH, true, 0x00000000);

		var leftA:Int = (gradientLeftColor >> 24) & 0xFF;
		var leftR:Int = (gradientLeftColor >> 16) & 0xFF;
		var leftG:Int = (gradientLeftColor >> 8) & 0xFF;
		var leftB:Int = gradientLeftColor & 0xFF;
		var rightA:Int = (gradientRightColor >> 24) & 0xFF;
		var rightR:Int = (gradientRightColor >> 16) & 0xFF;
		var rightG:Int = (gradientRightColor >> 8) & 0xFF;
		var rightB:Int = gradientRightColor & 0xFF;

		for (x in 0...totalW)
		{
			var t:Float = x / Math.max(totalW - 1, 1);
			var a:Int = Std.int(leftA + (rightA - leftA) * t);
			var r:Int = Std.int(leftR + (rightR - leftR) * t);
			var g:Int = Std.int(leftG + (rightG - leftG) * t);
			var b:Int = Std.int(leftB + (rightB - leftB) * t);
			var argb:Int = (a << 24) | (r << 16) | (g << 8) | b;
			gradientBitmap.fillRect(new Rectangle(x, 0, 1, totalH), argb);
		}

		if (leftBar != null)
		{
			leftBar.loadGraphic(gradientBitmap);
			leftBar.antialiasing = ClientPrefs.data.antialiasing;
			leftBar.color = FlxColor.WHITE;
		}
		if (rightBar != null)
		{
			rightBar.makeGraphic(Std.int(bg.width), Std.int(bg.height), FlxColor.BLACK);
			rightBar.antialiasing = ClientPrefs.data.antialiasing;
			rightBar.color = FlxColor.WHITE;
		}
		updateBar();
	}

	public function updateBar()
	{
		if(leftBar == null || rightBar == null) return;

		leftBar.setPosition(bg.x, bg.y);
		rightBar.setPosition(bg.x, bg.y);

		var leftSize:Float = 0;
		if(leftToRight) leftSize = FlxMath.lerp(0, barWidth, percent / 100);
		else leftSize = FlxMath.lerp(0, barWidth, 1 - percent / 100);

		leftBar.clipRect.width = leftSize;
		leftBar.clipRect.height = barHeight;
		leftBar.clipRect.x = barOffset.x;
		leftBar.clipRect.y = barOffset.y;

		rightBar.clipRect.width = barWidth - leftSize;
		rightBar.clipRect.height = barHeight;
		rightBar.clipRect.x = barOffset.x + leftSize;
		rightBar.clipRect.y = barOffset.y;

		barCenter = leftBar.x + leftSize + barOffset.x;

		if(stripedOverlay != null && showStripes)
		{
			stripedOverlay.clipRect = new FlxRect(barOffset.x, barOffset.y, barWidth, barHeight);
			stripedOverlay.clipRect = stripedOverlay.clipRect;
			stripedOverlay.visible = true;
		}
		else if(stripedOverlay != null)
		{
			stripedOverlay.visible = false;
		}

		leftBar.clipRect = leftBar.clipRect;
		rightBar.clipRect = rightBar.clipRect;
	}

	public function createStripedOverlay()
	{
		if(stripedOverlay == null || bg == null) return;
		
		var width:Int = Std.int(bg.width);
		var height:Int = Std.int(bg.height);
		var stripeW:Int = stripeWidth;
		var gap:Int = stripeGap;
		var angleRad:Float = stripeAngle * Math.PI / 180;
		
		var diagonal:Float = Math.sqrt(width * width + height * height);
		var totalStripeWidth:Int = stripeW + gap;
		
		var padding:Int = Math.ceil(diagonal);
		var textureSize:Int = Math.ceil(diagonal) + padding * 2;
		
		var tempBmp:BitmapData = new BitmapData(textureSize, textureSize, true, 0x00000000);
		
		var numStripes:Int = Math.ceil(textureSize / totalStripeWidth) + 2;
		for(i in 0...numStripes)
		{
			var x:Float = i * totalStripeWidth;
			tempBmp.fillRect(new Rectangle(x, 0, stripeW, textureSize), stripeColor);
		}
		
		var rotatedBmp:BitmapData = new BitmapData(textureSize, textureSize, true, 0x00000000);
		var matrix:Matrix = new Matrix();
		matrix.translate(-textureSize / 2, -textureSize / 2);
		matrix.rotate(-angleRad);
		matrix.translate(textureSize / 2, textureSize / 2);
		rotatedBmp.draw(tempBmp, matrix);
		
		var finalBmp:BitmapData = new BitmapData(width, height, true, 0x00000000);
		var srcX:Int = Std.int((textureSize - width) / 2);
		var srcY:Int = Std.int((textureSize - height) / 2);
		finalBmp.copyPixels(rotatedBmp, new Rectangle(srcX, srcY, width, height), new Point(0, 0));
		
		stripedOverlay.loadGraphic(finalBmp);
		stripedOverlay.visible = showStripes;
		updateBar();
	}
	
	public function regenerateClips()
	{
		if(leftBar != null)
		{
			leftBar.setGraphicSize(Std.int(bg.width), Std.int(bg.height));
			leftBar.updateHitbox();
			leftBar.clipRect = new FlxRect(0, 0, Std.int(bg.width), Std.int(bg.height));
		}
		if(rightBar != null)
		{
			rightBar.setGraphicSize(Std.int(bg.width), Std.int(bg.height));
			rightBar.updateHitbox();
			rightBar.clipRect = new FlxRect(0, 0, Std.int(bg.width), Std.int(bg.height));
		}
		if(showStripes && stripedOverlay != null)
		{
			createStripedOverlay();
		}
		updateBar();
	}

	private function set_percent(value:Float)
	{
		var doUpdate:Bool = false;
		if(value != percent) doUpdate = true;
		percent = value;

		if(doUpdate) updateBar();
		return value;
	}

	private function set_leftToRight(value:Bool)
	{
		leftToRight = value;
		updateBar();
		return value;
	}

	private function set_barWidth(value:Int)
	{
		barWidth = value;
		regenerateClips();
		return value;
	}

	private function set_barHeight(value:Int)
	{
		barHeight = value;
		regenerateClips();
		return value;
	}
}

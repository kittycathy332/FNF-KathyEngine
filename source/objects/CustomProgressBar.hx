package objects;

import flixel.FlxSprite;
import flixel.group.FlxGroup;
import flixel.util.FlxColor;
import flixel.tweens.FlxTween;
import flixel.tweens.FlxEase;
import flixel.text.FlxText;
import flixel.math.FlxMath;
import openfl.display.BitmapData;
import openfl.display.Shape;
import openfl.geom.Matrix;
import openfl.display.GradientType;
import openfl.display.SpreadMethod;
import openfl.display.InterpolationMethod;

/**
 * 平行四边形进度条组件（移植自 Mint-Archive / BA 项目）。
 * 支持渐变色、发光脉冲、波浪边缘、lerp 平滑、完成时闪光。
 *
 * 移动端注意：波浪效果会每帧重建 BitmapData，默认关闭；
 * 需要的场合用 setWaveEffect(true) 显式开启（桌面可用）。
 */
class CustomProgressBar extends FlxGroup
{
	public static var THEME_BLUE_ARCHIVE:Array<FlxColor> = [0x80404040, 0xFF87CEEB, 0xFF4169E1, FlxColor.WHITE];
	public static var THEME_FIRE:Array<FlxColor> = [0x80404040, 0xFFFF4500, 0xFFFF0000, FlxColor.WHITE];
	public static var THEME_NEON:Array<FlxColor> = [0x80404040, 0xFF00FF00, 0xFF00AA00, FlxColor.WHITE];
	public static var THEME_PURPLE:Array<FlxColor> = [0x80404040, 0xFFDA70D6, 0xFF8A2BE2, FlxColor.WHITE];
	public static var THEME_GOLD:Array<FlxColor> = [0x80404040, 0xFFFFD700, 0xFFB8860B, FlxColor.WHITE];

	public var barWidth:Float;
	public var barHeight:Float;
	public var x:Float;
	public var y:Float;

	public var skewAngle:Float = 15;

	private var _progress:Float = 0;
	public var progress(get, set):Float;

	private var background:FlxSprite;
	private var progressFill:FlxSprite;
	public var progressText:FlxText;
	private var glowEffect:FlxSprite;

	public var backgroundColor:FlxColor = 0x80404040;
	public var progressColor:FlxColor = 0xFF87CEEB;
	public var progressColorEnd:FlxColor = 0xFF4169E1;
	public var textColor:FlxColor = FlxColor.WHITE;
	public var glowColor:FlxColor = 0xFF87CEEB;

	public var animationDuration:Float = 0.5;
	public var useGlowEffect:Bool = true;
	public var useTextDisplay:Bool = true;

	public var textSize:Int = 16;
	public var textFormat:String = "{progress}%";

	private var currentTween:FlxTween;
	private var glowTween:FlxTween;
	private var lastUpdateTime:Float = 0;
	private var updateThreshold:Float = 0.016;

	private var displayProgress:Float = 0;
	private var targetProgressValue:Float = 0;
	private var lerpSpeed:Float = 3.0;
	private var useLerpAnimation:Bool = true;

	private var useWaveEffect:Bool = false;
	private var waveAmplitude:Float = 2.0;
	private var waveFrequency:Float = 2.0;
	private var wavePhase:Float = 0;

	private var borderEffect:FlxSprite;
	private var useBorderEffect:Bool = true;
	private var borderColor:FlxColor = 0xFFFFFFFF;
	private var borderThickness:Float = 2;
	private var borderTween:FlxTween;

	private var completionEffect:FlxSprite;
	private var isCompletionAnimationActive:Bool = false;

	/** 文字用字体路径；留空则用系统默认 */
	public var font:String = null;

	public function new(x:Float = 0, y:Float = 0, width:Float = 300, height:Float = 20)
	{
		super();
		this.x = x;
		this.y = y;
		this.barWidth = width;
		this.barHeight = height;
		createComponents();
		updateVisuals(true);
	}

	private function createComponents():Void
	{
		background = new FlxSprite(x, y);
		add(background);

		progressFill = new FlxSprite(x, y);
		add(progressFill);

		if (useGlowEffect)
		{
			glowEffect = new FlxSprite(x, y);
			glowEffect.alpha = 0.6;
			add(glowEffect);
		}

		if (useBorderEffect)
		{
			borderEffect = new FlxSprite(x - borderThickness, y - borderThickness);
			add(borderEffect);
		}

		if (useTextDisplay)
		{
			progressText = new FlxText(x, y, barWidth, "0%", textSize);
			if (font != null) progressText.setFormat(font, textSize, textColor, CENTER);
			else progressText.setFormat(null, textSize, textColor, CENTER);
			progressText.y = y + (barHeight - progressText.height) / 2;
			add(progressText);
		}
	}

	private function createParallelogramShape(width:Float, height:Float, color:FlxColor, isGradient:Bool = false):BitmapData
	{
		var skewOffset = height * Math.tan(skewAngle * Math.PI / 180);
		// 波浪画在填充右端（水流前沿），向右最多突出 waveAmplitude，位图多留一点宽度避免被裁切
		var waveOn:Bool = useWaveEffect && isGradient && width > 0 && height > 0;
		var extraW:Float = waveOn ? (waveAmplitude + 2) : 0;
		var bmd = new BitmapData(
			Std.int(Math.max(1, width + Math.abs(skewOffset) + extraW)),
			Std.int(Math.max(1, height)), true, 0x00000000);
		var shape = new Shape();

		if (isGradient)
		{
			var matrix = new Matrix();
			matrix.createGradientBox(width, height, 0, 0, 0);
			shape.graphics.beginGradientFill(
				GradientType.LINEAR,
				[progressColor, progressColorEnd], [1.0, 1.0], [0, 255], matrix,
				SpreadMethod.PAD, InterpolationMethod.RGB);
		}
		else shape.graphics.beginFill(color);

		if (waveOn)
		{
			// 顶边保持直线：左上 -> 右上
			shape.graphics.moveTo(Math.abs(skewOffset), 0);
			shape.graphics.lineTo(width + Math.abs(skewOffset), 0);
			// 右斜边做正弦起伏：沿右边缘自上而下，x 在斜线基准上波动（像水流前端）
			var step = 2;
			var steps:Int = Std.int(height / step);
			for (i in 0...steps)
			{
				var yy:Float = i * step;
				var baseX:Float = width + Math.abs(skewOffset) - (yy / height) * Math.abs(skewOffset);
				var xx:Float = baseX + waveAmplitude * Math.sin((yy / height) * Math.PI * 2 * waveFrequency + wavePhase);
				shape.graphics.lineTo(xx, yy);
			}
			shape.graphics.lineTo(width, height);
			shape.graphics.lineTo(0, height);
			shape.graphics.lineTo(Math.abs(skewOffset), 0);
		}
		else
		{
			shape.graphics.moveTo(Math.abs(skewOffset), 0);
			shape.graphics.lineTo(width + Math.abs(skewOffset), 0);
			shape.graphics.lineTo(width, height);
			shape.graphics.lineTo(0, height);
			shape.graphics.lineTo(Math.abs(skewOffset), 0);
		}

		shape.graphics.endFill();
		bmd.draw(shape);
		return bmd;
	}

	private function updateVisuals(force:Bool = false):Void
	{
		var now = haxe.Timer.stamp();
		if (!force && now - lastUpdateTime < updateThreshold) return;
		lastUpdateTime = now;

		if (background.graphic == null)
			background.loadGraphic(createParallelogramShape(barWidth, barHeight, backgroundColor));

		var fillWidth = barWidth * _progress;
		if (fillWidth > 0.5)
		{
			progressFill.loadGraphic(createParallelogramShape(fillWidth, barHeight, progressColor, true));
			progressFill.visible = true;
		}
		else progressFill.visible = false;

		if (useGlowEffect && glowEffect != null && _progress > 0)
		{
			var glowWidth = fillWidth + 4;
			glowEffect.loadGraphic(createParallelogramShape(glowWidth, barHeight + 4, glowColor));
			glowEffect.x = x - 2;
			glowEffect.y = y - 2;
			glowEffect.visible = true;
			if (glowTween == null)
				glowTween = FlxTween.tween(glowEffect, {alpha: 0.3}, 1.0, {type: PINGPONG, ease: FlxEase.sineInOut});
		}
		else if (glowEffect != null)
		{
			glowEffect.visible = false;
			if (glowTween != null) { glowTween.cancel(); glowTween = null; }
		}

		if (useBorderEffect && borderEffect != null) updateBorderEffect();

		if (useTextDisplay && progressText != null)
		{
			progressText.text = textFormat.split("{progress}").join(Std.string(Std.int(_progress * 100)));
			progressText.x = x + (barWidth - progressText.width) / 2;
		}
	}

	private function updateBorderEffect():Void
	{
		var bw = barWidth + borderThickness * 2;
		var bh = barHeight + borderThickness * 2;
		var skewOffset = bh * Math.tan(skewAngle * Math.PI / 180);
		var bmd = new BitmapData(Std.int(bw + Math.abs(skewOffset)), Std.int(bh), true, 0x00000000);
		var shape = new Shape();
		shape.graphics.lineStyle(borderThickness, borderColor, 1);
		shape.graphics.moveTo(Math.abs(skewOffset), 0);
		shape.graphics.lineTo(bw + Math.abs(skewOffset), 0);
		shape.graphics.lineTo(bw, bh);
		shape.graphics.lineTo(0, bh);
		shape.graphics.lineTo(Math.abs(skewOffset), 0);
		shape.graphics.endFill();
		bmd.draw(shape);
		borderEffect.loadGraphic(bmd);
		borderEffect.x = x - borderThickness;
		borderEffect.y = y - borderThickness;

		if (_progress >= 1.0)
		{
			if (borderTween == null)
			{
				borderEffect.alpha = 1;
				borderTween = FlxTween.tween(borderEffect, {alpha: 0.2}, 0.8, {type: PINGPONG, ease: FlxEase.sineInOut});
			}
		}
		else
		{
			if (borderTween != null) { borderTween.cancel(); borderTween = null; }
			borderEffect.alpha = 0.5;
		}
	}

	public function setProgress(value:Float, animated:Bool = true):Void
	{
		value = Math.max(0, Math.min(1, value));
		var wasComplete = _progress >= 1.0;
		var isNowComplete = value >= 1.0;
		if (Math.abs(targetProgressValue - value) < 0.001) return;

		targetProgressValue = value;
		if (animated && useLerpAnimation)
		{
			// lerp 在 update 里处理
		}
		else if (animated && animationDuration > 0)
		{
			if (currentTween != null) currentTween.cancel();
			currentTween = FlxTween.tween(this, {displayProgress: value}, animationDuration, {
				ease: FlxEase.quadOut,
				onUpdate: function(_) { _progress = displayProgress; updateVisuals(); },
				onComplete: function(_) currentTween = null
			});
		}
		else
		{
			displayProgress = value;
			_progress = value;
			updateVisuals(true);
		}

		if (!wasComplete && isNowComplete) playCompletionAnimation();
	}

	private function playCompletionAnimation():Void
	{
		if (isCompletionAnimationActive) return;
		isCompletionAnimationActive = true;

		if (completionEffect == null)
		{
			completionEffect = new FlxSprite(x, y);
			completionEffect.loadGraphic(createParallelogramShape(barWidth, barHeight, 0xFFFFFFFF));
			completionEffect.alpha = 0;
			add(completionEffect);
		}
		FlxTween.tween(completionEffect, {alpha: 0.8}, 0.2, {
			ease: FlxEase.quadOut,
			onComplete: function(_) FlxTween.tween(completionEffect, {alpha: 0}, 0.3, {
				ease: FlxEase.quadIn,
				onComplete: function(_) isCompletionAnimationActive = false
			})
		});

		var s = 1.05;
		var bx = background.scale.x, by = background.scale.y;
		FlxTween.tween(background.scale, {x: bx * s, y: by * s}, 0.2, {
			ease: FlxEase.backOut,
			onComplete: function(_) FlxTween.tween(background.scale, {x: bx, y: by}, 0.2, {ease: FlxEase.backIn})
		});
		if (progressFill.visible)
		{
			var fx = progressFill.scale.x, fy = progressFill.scale.y;
			FlxTween.tween(progressFill.scale, {x: fx * s, y: fy * s}, 0.2, {
				ease: FlxEase.backOut,
				onComplete: function(_) FlxTween.tween(progressFill.scale, {x: fx, y: fy}, 0.2, {ease: FlxEase.backIn})
			});
		}
	}

	public function setPosition(newX:Float, newY:Float):Void
	{
		x = newX; y = newY;
		background.x = x; background.y = y;
		progressFill.x = x; progressFill.y = y;
		if (glowEffect != null) { glowEffect.x = x - 2; glowEffect.y = y - 2; }
		if (borderEffect != null) { borderEffect.x = x - borderThickness; borderEffect.y = y - borderThickness; }
		if (progressText != null)
		{
			progressText.x = x + (barWidth - progressText.width) / 2;
			progressText.y = y + (barHeight - progressText.height) / 2;
		}
		if (completionEffect != null) { completionEffect.x = x; completionEffect.y = y; }
	}

	public function setSize(width:Float, height:Float):Void
	{
		barWidth = width; barHeight = height;
		if (progressText != null) progressText.fieldWidth = barWidth;
		updateVisuals(true);
	}

	public function setColorTheme(bg:FlxColor, start:FlxColor, end:FlxColor, ?txt:FlxColor):Void
	{
		backgroundColor = bg; progressColor = start; progressColorEnd = end;
		if (txt != null) textColor = txt;
		if (progressText != null) progressText.color = textColor;
		// 背景/边框只在尺寸/颜色变化时重建
		background.graphic = null;
		updateVisuals(true);
	}

	public function setSkewAngle(angle:Float):Void { skewAngle = angle; updateVisuals(true); }
	public function setLerpAnimation(enabled:Bool, speed:Float = 3.0):Void { useLerpAnimation = enabled; lerpSpeed = speed; }
	public function setWaveEffect(enabled:Bool, amplitude:Float = 2.0, frequency:Float = 2.0):Void
	{
		useWaveEffect = enabled; waveAmplitude = amplitude; waveFrequency = frequency; updateVisuals(true);
	}
	public function setBorderEffect(enabled:Bool, color:FlxColor = 0xFFFFFFFF, thickness:Float = 2):Void
	{
		useBorderEffect = enabled; borderColor = color; borderThickness = thickness;
		if (enabled && borderEffect == null) { borderEffect = new FlxSprite(x - thickness, y - thickness); add(borderEffect); }
		else if (!enabled && borderEffect != null)
		{
			if (borderTween != null) { borderTween.cancel(); borderTween = null; }
			remove(borderEffect); borderEffect.destroy(); borderEffect = null;
		}
		updateVisuals(true);
	}

	public function applyTheme(theme:Array<FlxColor>):Void
	{
		if (theme != null && theme.length >= 4) setColorTheme(theme[0], theme[1], theme[2], theme[3]);
	}

	public function reset():Void
	{
		if (currentTween != null) { currentTween.cancel(); currentTween = null; }
		if (glowTween != null) { glowTween.cancel(); glowTween = null; }
		_progress = 0; displayProgress = 0; targetProgressValue = 0;
		updateVisuals(true);
	}

	public function complete():Void { setProgress(1.0, true); }
	public function getProgressPercent():Int { return Std.int(_progress * 100); }
	public function isComplete():Bool { return _progress >= 1.0; }
	public function getDisplayProgress():Float { return displayProgress; }

	private function get_progress():Float { return _progress; }
	private function set_progress(value:Float):Float { setProgress(value, false); return _progress; }

	override public function update(elapsed:Float):Void
	{
		super.update(elapsed);

		if (useLerpAnimation && Math.abs(displayProgress - targetProgressValue) > 0.001)
		{
			var lf = Math.min(lerpSpeed * elapsed, 1.0);
			var eased = 1 - Math.pow(1 - lf, 4);
			displayProgress = FlxMath.lerp(displayProgress, targetProgressValue, eased);
			_progress = displayProgress;
			if (Math.abs(displayProgress - targetProgressValue) < 0.001)
			{
				displayProgress = targetProgressValue;
				_progress = targetProgressValue;
			}
			updateVisuals();
		}

		if (useWaveEffect)
		{
			wavePhase += elapsed * 3;
			if (wavePhase > Math.PI * 2) wavePhase -= Math.PI * 2;
			updateVisuals();
		}
	}

	override public function destroy():Void
	{
		if (currentTween != null) { currentTween.cancel(); currentTween = null; }
		if (glowTween != null) { glowTween.cancel(); glowTween = null; }
		if (borderTween != null) { borderTween.cancel(); borderTween = null; }
		if (completionEffect != null) { completionEffect.destroy(); completionEffect = null; }
		super.destroy();
	}
}

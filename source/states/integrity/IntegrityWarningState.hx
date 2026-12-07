package states.integrity;

#if android
import flixel.FlxState;
import flixel.graphics.FlxGraphic;
import openfl.display.BitmapData;
import openfl.display.Shape;
import backend.integrity.AppIntegrity;
import backend.integrity.IntegrityResult;
import states.TitleState;
import Main;

/**
 * Android 专属：启动时的完整性提示界面。
 * 仅当包名 / 签名证书 /（可选）APK 哈希与发布版不一致，且设置里的「显示完整性提示」开启时出现；
 * 玩家确认后进入原本要启动的状态。
 *
 * 不调用 addTouchPad()：MobileData.init() 在 Logo/Title 状态才执行，
 * 而本界面可能比它们更早出现，触控方案表此时为空会让 TouchPad.new() 抛异常。
 *
 * 多语言：首次启动时由 FirstLaunchState 保存语言后再进入本界面；
 * 其它情况由 Main 在 postGameStart（ClientPrefs.loadPrefs + Language.load 之后）切入。
 */
class IntegrityWarningState extends MusicBeatState
{
	/** 提示结束后要进入的启动状态实例（可能是 Logo / FlxSplash / Title 等）。 */
	public static var pendingState:FlxState = null;

	/** 首次设置尚未完成时，先标记；等 FirstLaunchState 保存并加载语言后再弹提示。 */
	public static var showAfterFirstLaunch:Bool = false;

	static inline var PANEL_BG:Int = 0xFF161B22;
	static inline var PANEL_EDGE:Int = 0xFF30363D;
	static inline var HEADER_BG:Int = 0xFF21262D;
	static inline var ACCENT:Int = 0xFF56B6C2;
	static inline var AMBER:Int = 0xFFE3B341;
	static inline var TEXT_MAIN:Int = 0xFFE6EDF3;
	static inline var TEXT_MUTED:Int = 0xFF8B949E;

	static inline var BTN_OK_EDGE:Int = 0xFF58A6FF;
	static inline var BTN_OK_FILL:Int = 0xFF1F6FEB;
	static inline var BTN_OK_EDGE_HOVER:Int = 0xFF79C0FF;
	static inline var BTN_OK_FILL_HOVER:Int = 0xFF388BFD;

	static inline var BTN_EXIT_EDGE:Int = 0xFFF85149;
	static inline var BTN_EXIT_FILL:Int = 0xFFA40E26;
	static inline var BTN_EXIT_EDGE_HOVER:Int = 0xFFFF7B72;
	static inline var BTN_EXIT_FILL_HOVER:Int = 0xFFC1263B;

	static inline var BTN_REPO_EDGE:Int = 0xFF3FB950;
	static inline var BTN_REPO_FILL:Int = 0xFF238636;
	static inline var BTN_REPO_EDGE_HOVER:Int = 0xFF56D364;
	static inline var BTN_REPO_FILL_HOVER:Int = 0xFF2EA043;

	static inline var REPO_URL:String = 'https://github.com/kittycathy114/FNF-KathyEngine';

	var result:IntegrityResult;
	var panelX:Float;
	var panelY:Float;
	var panelW:Float;
	var panelH:Float;

	var btnContinue:FlxSprite;
	var btnContinueEdge:FlxSprite;
	var btnContinueFill:FlxSprite;
	var btnRepo:FlxSprite;
	var btnRepoEdge:FlxSprite;
	var btnRepoFill:FlxSprite;
	var btnExit:FlxSprite;
	var btnExitEdge:FlxSprite;
	var btnExitFill:FlxSprite;

	var continueHovered:Bool = false;
	var repoHovered:Bool = false;
	var exitHovered:Bool = false;
	var pressedButton:Int = -1;
	var leaving:Bool = false;

	public function new(result:IntegrityResult)
	{
		this.result = (result != null) ? result : AppIntegrity.check();
		super();
	}

	override function create():Void
	{
		super.create();

		addRect(0, 0, FlxG.width, FlxG.height, 0xFF0D1117);
		var topStrip:FlxSprite = addRect(0, 0, FlxG.width, 4, ACCENT);
		topStrip.alpha = 0.55;
		var bottomStrip:FlxSprite = addRect(0, FlxG.height - 4, FlxG.width, 4, ACCENT);
		bottomStrip.alpha = 0.35;

		panelW = Math.min(FlxG.width - 64, 980);
		panelH = Math.min(FlxG.height - 56, 604);
		panelX = (FlxG.width - panelW) / 2;
		panelY = (FlxG.height - panelH) / 2;

		var shadow:FlxSprite = addRect(panelX + 10, panelY + 12, panelW, panelH, 0xFF000000);
		shadow.alpha = 0.48;

		addRect(panelX, panelY, panelW, panelH, PANEL_BG);
		addRect(panelX, panelY, panelW, 3, PANEL_EDGE);
		addRect(panelX, panelY + panelH - 3, panelW, 3, PANEL_EDGE);
		addRect(panelX, panelY, 3, panelH, PANEL_EDGE);
		addRect(panelX + panelW - 3, panelY, 3, panelH, PANEL_EDGE);

		// 四角装饰，让卡片不至于像一块纯色方块
		addRect(panelX, panelY, 64, 5, ACCENT);
		addRect(panelX, panelY, 5, 48, ACCENT);
		addRect(panelX + panelW - 64, panelY + panelH - 5, 64, 5, ACCENT);
		addRect(panelX + panelW - 5, panelY + panelH - 48, 5, 48, ACCENT);

		addRect(panelX + 3, panelY + 3, panelW - 6, 54, HEADER_BG);
		addRect(panelX + 3, panelY + 3, 6, 54, ACCENT);
		addText(panelX + 24, panelY + 15, panelW - 48, 28, Language.get('integrity_badge'), 18, ACCENT, LEFT, false);
		addRect(panelX + 3, panelY + 57, panelW - 6, 2, PANEL_EDGE);

		var left:Float = panelX + 34;
		var contentW:Float = panelW - 68;

		// 主标题
		addRect(left, panelY + 78, 4, 54, AMBER);
		addText(left + 16, panelY + 74, contentW - 16, 62, Language.get('integrity_header'), 26, TEXT_MAIN, LEFT, true);

		// 差异清单
		var sectionY:Float = panelY + 150;
		addText(left, sectionY, contentW, 24, Language.get('integrity_issue_title'), 15, ACCENT, LEFT, false);
		addRect(left, sectionY + 24, contentW, 1, PANEL_EDGE);

		var issueY:Float = sectionY + 36;
		for (issue in result.issues)
		{
			addRect(left, issueY + 7, 7, 7, AMBER);
			addText(left + 18, issueY, contentW - 18, 28, Language.get(issue.key, issue.params), 17, TEXT_MAIN, LEFT, true);
			issueY += 32;
		}
		if (result.issues.length == 0)
			addText(left + 18, issueY, contentW - 18, 26, '-', 17, TEXT_MUTED, LEFT, false);

		// 当前应用信息
		var detailY:Float = panelY + 286;
		addText(left, detailY, contentW, 24, Language.get('integrity_details_title'), 15, ACCENT, LEFT, false);
		addRect(left, detailY + 24, contentW, 1, PANEL_EDGE);

		var details:String = Language.get('integrity_details', [result.packageName, formatHash(result.certSha256)]);
		addText(left, detailY + 34, contentW, 64, details, 16, TEXT_MUTED, LEFT, false);

		// 建议文案（含「可在设置中关闭」提示，可能折成 2-3 行，留足高度）
		addText(left, panelY + 400, contentW, 60, Language.get('integrity_footer'), 15, TEXT_MUTED, LEFT, false);

		// 三按钮 + 键位提示
		var buttonW:Int = 196;
		var buttonH:Int = 56;
		var gap:Int = 22;
		var totalW:Int = buttonW * 3 + gap * 2;
		var buttonY:Float = panelY + panelH - 104;
		var startX:Float = panelX + (panelW - totalW) / 2;
		var repoX:Float = startX + buttonW + gap;
		var exitX:Float = repoX + buttonW + gap;

		// kind: 0 = 继续，1 = 仓库，2 = 退出
		makeButton(startX, buttonY, buttonW, buttonH, Language.get('integrity_continue_button'), 0);
		makeButton(repoX, buttonY, buttonW, buttonH, Language.get('integrity_repo_button'), 1);
		makeButton(exitX, buttonY, buttonW, buttonH, Language.get('integrity_exit_button'), 2);

		addText(startX, buttonY + buttonH + 8, buttonW, 30, Language.get('integrity_hint_continue'), 12, TEXT_MUTED, CENTER, false);
		addText(repoX, buttonY + buttonH + 8, buttonW, 30, Language.get('integrity_hint_repo'), 12, TEXT_MUTED, CENTER, false);
		addText(exitX, buttonY + buttonH + 8, buttonW, 30, Language.get('integrity_hint_exit'), 12, TEXT_MUTED, CENTER, false);
	}

	function addRect(x:Float, y:Float, w:Float, h:Float, color:Int):FlxSprite
	{
		var sprite:FlxSprite = new FlxSprite(x, y).makeGraphic(Std.int(w), Std.int(h), color);
		sprite.scrollFactor.set();
		add(sprite);
		return sprite;
	}

	function addRoundedRect(x:Float, y:Float, w:Int, h:Int, radius:Int, color:Int):FlxSprite
	{
		var bitmap:BitmapData = new BitmapData(w, h, true, 0x00000000);
		var shape:Shape = new Shape();
		shape.graphics.beginFill(color, 1);
		shape.graphics.drawRoundRect(0, 0, w, h, radius, radius);
		shape.graphics.endFill();
		bitmap.draw(shape);

		var graphic:FlxGraphic = FlxGraphic.fromBitmapData(bitmap, true, null, false);
		var sprite:FlxSprite = new FlxSprite(x, y);
		sprite.frames = graphic.imageFrame;
		sprite.scrollFactor.set();
		add(sprite);
		return sprite;
	}

	function addText(x:Float, y:Float, w:Float, h:Float, text:String, size:Int, color:Int, align:FlxTextAlign,
		hasBorder:Bool = true):FlxText
	{
		var label:FlxText = new FlxText(x, y, Std.int(w), text, size);
		label.setFormat(Paths.font(Language.get('game_font')), size, color, align,
			hasBorder ? FlxTextBorderStyle.OUTLINE : FlxTextBorderStyle.NONE, FlxColor.BLACK);
		label.borderSize = hasBorder ? 2 : 0;
		label.wordWrap = true;
		label.scrollFactor.set();
		add(label);
		return label;
	}

	function makeButton(x:Float, y:Float, w:Int, h:Int, label:String, kind:Int):Void
	{
		var edgeColor:Int = BTN_OK_EDGE;
		var fillColor:Int = BTN_OK_FILL;
		if (kind == 1)
		{
			edgeColor = BTN_REPO_EDGE;
			fillColor = BTN_REPO_FILL;
		}
		else if (kind == 2)
		{
			edgeColor = BTN_EXIT_EDGE;
			fillColor = BTN_EXIT_FILL;
		}

		var edge:FlxSprite = addRoundedRect(x, y, w, h, 10, edgeColor);
		var fill:FlxSprite = addRoundedRect(x + 3, y + 3, w - 6, h - 6, 7, fillColor);
		addText(x, y + (h - 28) / 2, w, 28, label, 20, TEXT_MAIN, CENTER, true);

		if (kind == 0)
		{
			btnContinue = edge;
			btnContinueEdge = edge;
			btnContinueFill = fill;
		}
		else if (kind == 1)
		{
			btnRepo = edge;
			btnRepoEdge = edge;
			btnRepoFill = fill;
		}
		else
		{
			btnExit = edge;
			btnExitEdge = edge;
			btnExitFill = fill;
		}
	}

	function setButtonHovered(kind:Int, hovered:Bool):Void
	{
		if (kind == 0)
		{
			btnContinueEdge.color = hovered ? BTN_OK_EDGE_HOVER : BTN_OK_EDGE;
			btnContinueFill.color = hovered ? BTN_OK_FILL_HOVER : BTN_OK_FILL;
		}
		else if (kind == 1)
		{
			btnRepoEdge.color = hovered ? BTN_REPO_EDGE_HOVER : BTN_REPO_EDGE;
			btnRepoFill.color = hovered ? BTN_REPO_FILL_HOVER : BTN_REPO_FILL;
		}
		else
		{
			btnExitEdge.color = hovered ? BTN_EXIT_EDGE_HOVER : BTN_EXIT_EDGE;
			btnExitFill.color = hovered ? BTN_EXIT_FILL_HOVER : BTN_EXIT_FILL;
		}
	}

	function formatHash(hash:String):String
	{
		if (hash == null || hash.length == 0)
			return '-';

		var chunks:Array<String> = [];
		var i:Int = 0;
		while (i < hash.length)
		{
			chunks.push(hash.substr(i, 16));
			i += 16;
		}
		return chunks.join('  ');
	}

	override function update(elapsed:Float):Void
	{
		if (!leaving)
		{
			var overContinue:Bool = FlxG.mouse.overlaps(btnContinue, FlxG.camera);
			var overRepo:Bool = FlxG.mouse.overlaps(btnRepo, FlxG.camera);
			var overExit:Bool = FlxG.mouse.overlaps(btnExit, FlxG.camera);

			if (overContinue != continueHovered)
			{
				continueHovered = overContinue;
				setButtonHovered(0, continueHovered);
			}
			if (overRepo != repoHovered)
			{
				repoHovered = overRepo;
				setButtonHovered(1, repoHovered);
			}
			if (overExit != exitHovered)
			{
				exitHovered = overExit;
				setButtonHovered(2, exitHovered);
			}

			var handledByMouse:Bool = false;

			// 按下只记录目标，松开且仍在同一个按钮上才执行，避免误触
			if (FlxG.mouse.justPressed)
			{
				if (overContinue)
					pressedButton = 0;
				else if (overRepo)
					pressedButton = 1;
				else if (overExit)
					pressedButton = 2;
				handledByMouse = (pressedButton >= 0);
			}
			else if (FlxG.mouse.justReleased && pressedButton >= 0)
			{
				var stillOver:Bool = switch (pressedButton)
				{
					case 0: overContinue;
					case 1: overRepo;
					case 2: overExit;
					default: false;
				};

				if (stillOver)
				{
					switch (pressedButton)
					{
						case 0:
							leaving = true;
							proceed();
						case 1:
							openRepo();
						case 2:
							leaving = true;
							Main.requestExit();
					}
				}
				pressedButton = -1;
				handledByMouse = true;
			}

			if (!handledByMouse && pressedButton < 0)
			{
				if (controls.ACCEPT)
				{
					leaving = true;
					proceed();
				}
				else if (controls.BACK)
				{
					leaving = true;
					Main.requestExit();
				}
				else if (FlxG.keys.justPressed.R)
				{
					openRepo();
				}
			}
		}
		super.update(elapsed);
	}

	function openRepo():Void
	{
		CoolUtil.browserLoad(REPO_URL);
	}

	function proceed():Void
	{
		var target:FlxState = (pendingState != null) ? pendingState : new TitleState();
		pendingState = null;
		// 提示状态现在总是在已有状态之后切入，走项目标准转场即可
		FlxTransitionableState.skipNextTransIn = false;
		FlxTransitionableState.skipNextTransOut = false;
		MusicBeatState.switchState(target);
	}
}
#end

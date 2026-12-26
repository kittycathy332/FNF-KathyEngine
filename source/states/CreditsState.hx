package states;

import objects.AttachedSprite;
import objects.VideoSprite;
import openfl.utils.Assets as OpenFlAssets;

class CreditsState extends MusicBeatState
{
	var curSelected:Int = -1;

	private var grpOptions:FlxTypedGroup<Alphabet>;
	private var iconArray:Array<AttachedSprite> = [];
	private var creditsStuff:Array<Array<String>> = [];

	var bg:FlxSprite;
	var descText:FlxText;
	var intendedColor:FlxColor;
	var descBox:AttachedSprite;

	var offsetThing:Float = -75;

	var previewImage:FlxSprite = null;
	#if VIDEOS_ALLOWED
	var previewVideo:VideoSprite = null;
	var previewSized:Bool = false;
	var videoFadeTween:FlxTween = null;
	var cachedVideo:VideoSprite = null;
	var cachedVideoPath:String = '';
	var previewVideoPath:String = '';
	#end

	/** 二级标题标记：credit[6] == 'h2'；其它非空值表示 credit 图标所在子目录。 */
	static inline function rowMeta(c:Array<String>):String
		return (c != null && c.length > 6 && c[6] != null) ? c[6] : null;

	override function create()
	{
		#if DISCORD_ALLOWED
		// Updating Discord Rich Presence
		DiscordClient.changePresence("In the Menus", null);
		#end

		persistentUpdate = true;
		bg = new FlxSprite().loadGraphic(Paths.image('menuDesat'));
		bg.antialiasing = ClientPrefs.data.antialiasing;
		add(bg);
		bg.screenCenter();
		
		grpOptions = new FlxTypedGroup<Alphabet>();
		add(grpOptions);

		#if MODS_ALLOWED
		for (mod in Mods.parseList().enabled) pushModCreditsToList(mod);
		#end

		var defaultList:Array<Array<String>> = [ //Name - Icon name - Description - Link - BG Color
			['Kathy Engine Members'],
			['KittyCathy',			'kathy',             'Head of Kathy Engine',                       'https://space.bilibili.com/392569149',		'D6C560'],
			[''],
			['Mobile Porting Team'],
			['HomuHomu833',			'homura',             'Head Porter of Psych Engine and Author of linc_luajit-rewriten',                       'https://youtube.com/@HomuHomu833',		'FFE7C0'],
			['Karim Akra',			'karim',			'Second Porter of Psych Engine',						'https://youtube.com/@Karim0690',		'FFB4F0'],
			['Moxie',				'moxie',			'Helper of Psych Engine Mobile',							'https://twitter.com/moxie_specalist',  'F592C4'],
			[''],
			["Psych Engine Team"],
			["Shadow Mario",		"shadowmario",		"Main Programmer and Head of Psych Engine",					"https://ko-fi.com/shadowmario",	"444444"],
			["Riveren",				"riveren",			"Main Artist/Animator of Psych Engine",						"https://x.com/riverennn",			"14967B"],
			[""],
			["Former Engine Members"],
			["bb-panzu",			"bb",				"Ex-Programmer of Psych Engine",							"https://x.com/bbsub3",				"3E813A"],
			[""],
			["Engine Contributors"],
			["crowplexus",			"crowplexus",	"Linux Support, HScript Iris, Input System v3, and Other PRs",	"https://twitter.com/IamMorwen",	"CFCFCF"],
			["Kamizeta",			"kamizeta",			"Creator of Pessy, Psych Engine's mascot.",				"https://www.instagram.com/cewweey/",	"D21C11"],
			["MaxNeton",			"maxneton",			"Loading Screen Easter Egg Artist/Animator.",	"https://bsky.app/profile/maxneton.bsky.social","3C2E4E"],
			["Keoiki",				"keoiki",			"Note Splash Animations and Latin Alphabet",				"https://x.com/Keoiki_",			"D2D2D2"],
			["SqirraRNG",			"sqirra",			"Crash Handler and Base code for\nChart Editor's Waveform",	"https://x.com/gedehari",			"E1843A"],
			["EliteMasterEric",		"mastereric",		"Runtime Shaders support and Other PRs",					"https://x.com/EliteMasterEric",	"FFBD40"],
			["MAJigsaw77",			"majigsaw",			".MP4 Video Loader Library (hxvlc)",						"https://x.com/MAJigsaw77",			"5F5F5F"],
			["iFlicky",				"flicky",			"Composer of Psync and Tea Time\nAnd some sound effects",	"https://x.com/flicky_i",			"9E29CF"],
			["KadeDev",				"kade",				"Fixed some issues on Chart Editor and Other PRs",			"https://x.com/kade0912",			"64A250"],
			["superpowers04",		"superpowers04",	"LUA JIT Fork",												"https://x.com/superpowers04",		"B957ED"],
			["CheemsAndFriends",	"cheems",			"Creator of FlxAnimate",									"https://x.com/CheemsnFriendos",	"E1E1E1"],
			[""],
			["Funkin' Crew"],
			["ninjamuffin99",		"ninjamuffin99",	"Programmer of Friday Night Funkin'",						"https://x.com/ninja_muffin99",		"CF2D2D"],
			["PhantomArcade",		"phantomarcade",	"Animator of Friday Night Funkin'",							"https://x.com/PhantomArcade3K",	"FADC45"],
			["evilsk8r",			"evilsk8r",			"Artist of Friday Night Funkin'",							"https://x.com/evilsk8r",			"5ABD4B"],
			["kawaisprite",			"kawaisprite",		"Composer of Friday Night Funkin'",							"https://x.com/kawaisprite",		"378FC7"],
			[""],
			// ["Psych Engine Discord"],
			// ["Join the Psych Ward!", "discord", "", "https://discord.gg/2ka77eMXDv", "5165F6"]
			[''],
			['- Special Thanks -'],
			['LS_Xenith',			'xenith',			'Moral Support',					'https://github.com/LSVoiid',						'6959CD'],
			[''],
			['NovaFlare Engine',	'',	'',	'',	'',	null, 'h2'],
			['Beihu',				'beihu',			'Main Programmer',					'https://space.bilibili.com/511083372',			'FFC0CB', null, 'NovaFlareEngine'],
			['MaoPou',				'maopou',			'Programmer',						'https://space.bilibili.com/1548393523',		'FFFFFF', null, 'NovaFlareEngine'],
			['VapireMox',			'vapiremox',		'hscript-iris-improved Developer',	'https://github.com/VapireMox',					'090C1A', null, 'NovaFlareEngine'],
			['Kangel',				'kangel',			'Programmer',						'https://github.com/kangeluwu',					'FFFFFF', null, 'NovaFlareEngine'],
			['Chiny',				'chiny',			'Credit state logic creator',		'https://space.bilibili.com/3493288327777064', 	'800080', null, 'NovaFlareEngine'],
			['TieGuo',				'tieguo',			'Ex-Programmer',					'https://space.bilibili.com/401733211',			'FF6600', null, 'NovaFlareEngine'],
			['Careful_Scarf_487',	'Careful_Scarf_487', 'Main Artist',						'https://b23.tv/DQ1a0jO',						'990000', null, 'NovaFlareEngine'],
			['MengQi',				'mengqi',			'Artist',							'https://space.bilibili.com/2130239542',		'9B5A67', null, 'NovaFlareEngine'],
			['AZjessica',			'AZjessica',		'Artist',							'https://b23.tv/GyqgrAO',						'DE444B', null, 'NovaFlareEngine'],
			['Ben Eyre',			'beneyre',			'FreePlay/Credit state artist',		'https://b23.tv/cB2uujD',						'FFCDA4', null, 'NovaFlareEngine'],
			['als',					'als',				'Open screen animation support',	'https://b23.tv/mNNX8R8',						'FF0000', null, 'NovaFlareEngine'],
			['blockDDDdark',		'ddd',				'Engine sound effort support',		'https://space.bilibili.com/401733211',			'5123A0', null, 'NovaFlareEngine'],
			[''],
			['JS Engine',			'',	'',	'',	'',	null, 'h2'],
			['Jordan Santiago',		'jor',				'Coded everything into JS Engine',	'https://twitter.com/JordansTweetsYT',		'FF9300', null, 'JSEngine'],
			['Stinko',				'stinkern',			'Coder',							'https://stinkernn.carrd.co/',				'555555', null, 'JSEngine'],
			['Moxie-Coder',			'moxie',			'Coder',							'https://github.com/moxie-coder',			'33B3BB', null, 'JSEngine'],
			['Denpa Engine',		'denpeak',			'Crossfade code used for this engine','https://github.com/UmbratheUmbreon/PublicDenpaEngine', 'FF9300', null, 'JSEngine'],
			['HRK. EXEX',			'hrk',				'Old video rendering mode,\nnote skipping and rating popup recycling', 'https://www.youtube.com/@HRK_EXEX/featured', '01F8FF', null, 'JSEngine'],
			['Buateds',				'buated',			'Initial idea of Rendering Mode',	'https://www.youtube.com/@buateds/featured','8E4016', null, 'JSEngine'],
			['SomeGuyWhoLovesCoding','sgwlc',			'Chart loading rewrite and Rendering Mode port','https://www.youtube.com/channel/UCMSusVA3DY-4EtiGP4zKAJA', 'FFBD40', null, 'JSEngine'],
			['Betopia',				'nothing',			'Freeplay Search bar creator',	'https://www.youtube.com/channel/UCfjyz9xRhZiRbLMteQloVeg', 'FFFFFF', null, 'JSEngine'],
			['CDEV Engine',			'cdev',				'Update Screen Creator',			'https://github.com/Core5570RYT/FNF-CDEV-Engine', '00427B', null, 'JSEngine'],
			['NotMagniill',			'magniill',			'Sustain Note Splashes code',		'https://github.com/notmagniill',			'FFBD40', null, 'JSEngine'],
			['chromasen',			'chromasen',		'Windows Notification Event code','https://www.youtube.com/channel/UCgGk4oZt3We-ktkEOV9HY1Q', 'FFFFFF', null, 'JSEngine'],
			['Erizur',				'Erizur',			'Cross-Platform Notification Event code','https://www.youtube.com/channel/UCdCAaQzt9yOGfFM0gJDJ4bQ', 'FFFFFF', null, 'JSEngine'],
			['Slushi (Andres)',		'slushi',			'Working Notification Event code','https://github.com/Slushi-Github/Slushi-Engine/tree/main', '8FD9D1', null, 'JSEngine'],
			['Nael2xd',				'nael',				'Note Multiplier, Notifications,\nChart Editor Autosave and Crash UI', 'https://www.youtube.com/@Nael2xd', '880000', null, 'JSEngine'],
			[''],
			['Seiun Engine',			'',				'',											'',																'',			null, 'h2'],
			['mo_hong',				'mohong',			'Main Programmer of Seiun Engine\n(Modified from Psych Engine)',	'https://space.bilibili.com/672029688',						'87CEEB',	null, 'SeiunEngine'],
			['Li.tmc',				'Li.tmc',			'Engine icon (Old Mohong Engine era)',							'https://space.bilibili.com/3537117498051255',				'FF69B4',	null, 'SeiunEngine'],
			['None',				'none',				'Android port',												'https://space.bilibili.com/392851046',						'A07275',	null, 'SeiunEngine'],
			['CitriSnow',			'CitriSnow',		'Scripting design ideas and continuous support',				'https://space.bilibili.com/1951803423',					'FFB6C1',	null, 'SeiunEngine'],
			['MuXue',				'muxue',			'Found countless bugs; major contributions to stability',		'https://space.bilibili.com/3493084289566971',				'87CEEB',	null, 'SeiunEngine'],
			['Pico',				'pico',				'Support since the MohongEngine era and valuable bug reports',	'https://space.bilibili.com/3546752359598592',				'97A2F2',	null, 'SeiunEngine'],
			['Wolf Yeying',			'xiaolangyeying',	'Bug reports contributing to engine stability',				'https://space.bilibili.com/3493115727972533',				'88B6D8',	null, 'SeiunEngine'],
			['A Cute BF',			'bfya',				'Moral support and ideas lol',									'https://space.bilibili.com/3546642993122123',				'67DFFF',	null, 'SeiunEngine'],
			['Bonus-XK',			'bonusxk',			'Author of FNF-MeteoricEngine; ideas and encouragement',		'https://space.bilibili.com/3461572190013717',				'00FF1A',	null, 'SeiunEngine'],
			[''],
			['OS Engine',			'',	'',	'',	'',	null, 'h2'],
			['notweuz_',			'weuz',				'Main Programmer of OS Engine',	'https://twitter.com/notweuz_',			'8633F2', null, 'OSEngine'],
			['nelifs',				'nelifs',			'Second Programmer and Designer of OS Engine', 'https://github.com/nelifs', '1C1C1C', null, 'OSEngine'],
			['Cooljer',				'cooljer',			'Main Artist of OS Engine',		'https://twitter.com/cooljer_',				'3360F2', null, 'OSEngine'],
		];
		
		for(i in defaultList)
			creditsStuff.push(i);
	
		for (i => credit in creditsStuff)
		{
			var meta:String = rowMeta(credit);
			var isSub:Bool = meta == 'h2';
			var folder:String = (meta != null && !isSub) ? meta : null;
			var isSelectable:Bool = !unselectableCheck(i);
			var optionText:Alphabet = new Alphabet(FlxG.width / 2, 300, credit[0], !isSelectable);
			optionText.isMenuItem = true;
			optionText.targetY = i;
			optionText.changeX = false;
			// 缩小行距，同屏显示更多条目；大标题字体本身保持不变
			optionText.distancePerItem.y = 82;
			if (isSelectable)
			{
				optionText.scaleX = 0.72;
				optionText.scaleY = 0.72;
			}
			else if (isSub)
			{
				// Alphabet 的居中偏移在设 alignment 时按当时 scale 计算，必须先缩放再对齐
				optionText.scaleX = 0.85;
				optionText.scaleY = 0.85;
				optionText.alignment = CENTERED;
			}
			optionText.snapToPosition();
			grpOptions.add(optionText);

			if(isSelectable)
			{
				if(credit[5] != null)
					Mods.currentModDirectory = credit[5];

				var str:String = 'credits/missing_icon';
				if(credit[1] != null && credit[1].length > 0)
				{
					var sub:String = (folder != null && folder.length > 0) ? folder + '/' : '';
					var fileName = 'credits/' + sub + credit[1];
					if (Paths.fileExists('images/$fileName.png', IMAGE)) str = fileName;
					else if (Paths.fileExists('images/$fileName-pixel.png', IMAGE)) str = fileName + '-pixel';
				}

				var icon:AttachedSprite = new AttachedSprite(str);
				if(str.endsWith('-pixel')) icon.antialiasing = false;
				icon.xAdd = optionText.width + 10;
				icon.sprTracker = optionText;

				// using a FlxGroup is too much fuss!
				iconArray.push(icon);
				add(icon);
				Mods.currentModDirectory = '';

				if(curSelected == -1) curSelected = i;
			}
			else if (!isSub) optionText.alignment = CENTERED;
		}
		
		descBox = new AttachedSprite();
		descBox.makeGraphic(1, 1, FlxColor.BLACK);
		descBox.xAdd = -10;
		descBox.yAdd = -10;
		descBox.alphaMult = 0.6;
		descBox.alpha = 0.6;
		add(descBox);

		descText = new FlxText(50, FlxG.height + offsetThing - 25, 1180, "", 32);
		descText.setFormat(Paths.font("vcr.ttf"), 32, FlxColor.WHITE, CENTER/*, FlxTextBorderStyle.OUTLINE, FlxColor.BLACK*/);
		descText.scrollFactor.set();
		//descText.borderSize = 2.4;
		descBox.sprTracker = descText;
		add(descText);

		bg.color = CoolUtil.colorFromString(creditsStuff[curSelected][4]);
		intendedColor = bg.color;
		changeSelection();

		addTouchPad('UP_DOWN', 'A_B');

		super.create();
	}

	var quitting:Bool = false;
	var holdTime:Float = 0;
	override function update(elapsed:Float)
	{
		if (FlxG.sound.music.volume < 0.7)
		{
			FlxG.sound.music.volume += 0.5 * elapsed;
		}

		#if VIDEOS_ALLOWED
		// onFormatSetup 可能在 VideoSprite 构造时就已触发；这里兜底把预览缩到固定尺寸
		if (!previewSized && previewVideo != null && previewVideo.videoSprite != null
			&& previewVideo.videoSprite.bitmap.bitmapData != null)
		{
			previewVideo.videoSprite.setGraphicSize(300);
			previewVideo.videoSprite.updateHitbox();
			centerVideoPreview();
			previewSized = true;
		}
		#end

		if(!quitting)
		{
			if(creditsStuff.length > 1)
			{
				var shiftMult:Int = 1;
				if(FlxG.keys.pressed.SHIFT) shiftMult = 3;

				var upP = controls.UI_UP_P;
				var downP = controls.UI_DOWN_P;

				// 鼠标滚轮：向上滚 = 上一项，与上下键方向一致
				if (FlxG.mouse.wheel != 0)
				{
					changeSelection(-shiftMult * FlxG.mouse.wheel);
					holdTime = 0;
				}

				if (upP)
				{
					changeSelection(-shiftMult);
					holdTime = 0;
				}
				if (downP)
				{
					changeSelection(shiftMult);
					holdTime = 0;
				}

				if(controls.UI_DOWN || controls.UI_UP)
				{
					var checkLastHold:Int = Math.floor((holdTime - 0.5) * 10);
					holdTime += elapsed;
					var checkNewHold:Int = Math.floor((holdTime - 0.5) * 10);

					if(holdTime > 0.5 && checkNewHold - checkLastHold > 0)
					{
						changeSelection((checkNewHold - checkLastHold) * (controls.UI_UP ? -shiftMult : shiftMult));
					}
				}
			}

			if(controls.ACCEPT && (creditsStuff[curSelected][3] == null || creditsStuff[curSelected][3].length > 4)) {
				CoolUtil.browserLoad(creditsStuff[curSelected][3]);
			}
			if (controls.BACK)
			{
				FlxG.sound.play(Paths.sound('cancelMenu'));
				quitting = true;
				if (previewTimer != null) { previewTimer.cancel(); previewTimer = null; }
				#if VIDEOS_ALLOWED
				clearPreview();
				#end
				MusicBeatState.switchState(new MainMenuState());
			}
		}
		
		for (item in grpOptions.members)
		{
			if(!item.bold)
			{
				var lerpVal:Float = Math.exp(-elapsed * 12);
				if(item.targetY == 0)
				{
					var lastX:Float = item.x;
					item.screenCenter(X);
					item.x = FlxMath.lerp(item.x - 70, lastX, lerpVal);
				}
				else
				{
					item.x = FlxMath.lerp(200 + -40 * Math.abs(item.targetY), item.x, lerpVal);
				}
			}
		}
		super.update(elapsed);
	}

	var moveTween:FlxTween = null;
	var previewTimer:FlxTimer = null;

	function schedulePreview():Void
	{
		// 快速滚动时不要每行都创建/销毁视频（hxvlc 解码上下文反复重建会报错）
		if (previewTimer != null) previewTimer.cancel();
		previewTimer = new FlxTimer().start(0.05, function(_:FlxTimer) {
			previewTimer = null;
			if (!quitting) updatePreview();
		});
	}

	#if VIDEOS_ALLOWED
	function centerVideoPreview():Void
	{
		if (previewVideo == null || previewVideo.videoSprite == null) return;
		// hxvlc 的 bitmap 挂在 OpenFL 顶层，用的是绝对舞台坐标；
		// 因此直接给 videoSprite 绝对位置，group 留在 (0,0)，不要再叠一层偏移。
		previewVideo.videoSprite.x = FlxG.width - 330;
		previewVideo.videoSprite.y = (FlxG.height - previewVideo.videoSprite.height) / 2;
	}
	#end

	function fadeOutPreview():Void
	{
		var oldImg:FlxSprite = previewImage;
		previewImage = null;
		#if VIDEOS_ALLOWED
		var oldVid:VideoSprite = previewVideo;
		previewVideo = null;
		#end

		if (oldImg != null)
			FlxTween.tween(oldImg, {alpha: 0}, 0.18, {ease: FlxEase.sineIn, onComplete: function(_) {
				remove(oldImg);
				oldImg.destroy();
			}});
		#if VIDEOS_ALLOWED
		if (oldVid != null)
		{
			// 不销毁解码上下文：缓存起来，回到该条目直接复用，避免 hxvlc 反复 new/destroy
			cachedVideo = oldVid;
			cachedVideoPath = previewVideoPath;
			// hxvlc 的内部 bitmap.visible=false，真正显示的是 FlxVideoSprite（FlxSprite）
			var vs = oldVid.videoSprite;
			if (videoFadeTween != null) { videoFadeTween.cancel(); videoFadeTween = null; }
			if (vs != null)
			{
				videoFadeTween = FlxTween.num(vs.alpha, 0, 0.18, {ease: FlxEase.sineIn, onComplete: function(_:FlxTween) {
					if (cachedVideo != oldVid) return; // 期间已回来复用了，别把它停掉
					remove(oldVid);
					oldVid.pause();
				}}, function(v:Float) { vs.alpha = v; });
			}
			else FlxTween.tween(oldVid, {alpha: 0}, 0.18, {ease: FlxEase.sineIn, onComplete: function(_) {
				if (cachedVideo != oldVid) return;
				remove(oldVid);
				oldVid.pause();
			}});
		}
		#end
	}

	function showBigIcon(folder:String, icon:String):Bool
	{
		var big:String = 'credits/$folder/bigIcon/$icon';
		if (!Paths.fileExists('images/$big.png', IMAGE)) return false;

		previewImage = new FlxSprite(FlxG.width - 330, 0);
		previewImage.loadGraphic(Paths.image(big));
		previewImage.setGraphicSize(300);
		previewImage.updateHitbox();
		previewImage.y = (FlxG.height - previewImage.height) / 2;
		previewImage.alpha = 0;
		add(previewImage);
		FlxTween.tween(previewImage, {alpha: 1}, 0.25, {ease: FlxEase.sineOut});
		return true;
	}

	function clearPreview():Void
	{
		if (previewImage != null)
		{
			remove(previewImage);
			previewImage.destroy();
			previewImage = null;
		}
		#if VIDEOS_ALLOWED
		if (cachedVideo != null)
		{
			remove(cachedVideo);
			cachedVideo.destroy();
			cachedVideo = null;
			cachedVideoPath = '';
		}
		if (previewVideo == null) return;
		remove(previewVideo);
		previewVideo.destroy();
		previewVideo = null;
		#end
	}

	function updatePreview():Void
	{
		fadeOutPreview();
		#if VIDEOS_ALLOWED
		previewSized = false;
		#end
		var c:Array<String> = creditsStuff[curSelected];
		var folder:String = rowMeta(c);
		if (folder == null || folder == 'h2' || c.length < 2 || c[1] == null || c[1].length == 0) return;

		#if VIDEOS_ALLOWED
		var path:String = Paths.video('credits/$folder/${c[1]}');
		var hasVideo:Bool = false;
		#if sys
		hasVideo = FileSystem.exists(path);
		#else
		hasVideo = OpenFlAssets.exists(path);
		#end
		if (hasVideo)
		{
			// 先铺一张大图兜底：即使视频设备不支持/解码失败，右侧也不会是空的
			showBigIcon(folder, c[1]);

			if (cachedVideo != null && cachedVideoPath == path)
			{
				previewVideo = cachedVideo;
				cachedVideo = null;
				previewVideoPath = path;
				add(previewVideo);
				FlxTween.cancelTweensOf(previewVideo);
				var vs = previewVideo.videoSprite;
				if (vs != null)
				{
					if (videoFadeTween != null) { videoFadeTween.cancel(); videoFadeTween = null; }
					vs.alpha = 0;
					videoFadeTween = FlxTween.num(0, 1, 0.25, {ease: FlxEase.sineOut}, function(v:Float) { vs.alpha = v; });
				}
				previewVideo.alpha = 1;
				centerVideoPreview();
				previewVideo.play();
				previewSized = true;
				return;
			}

			previewVideoPath = path;
			previewVideo = new VideoSprite(path, true, false, true);
			previewVideo.setPosition(0, 0);
			if (previewVideo.videoSprite != null)
			{
				previewVideo.videoSprite.setGraphicSize(300);
				previewVideo.videoSprite.updateHitbox();
				previewVideo.videoSprite.bitmap.onFormatSetup.add(function() {
					if (previewVideo == null || previewVideo.videoSprite == null) return;
					previewVideo.videoSprite.setGraphicSize(300);
					previewVideo.videoSprite.updateHitbox();
					centerVideoPreview();
				});
			}
			var vs = previewVideo.videoSprite;
			if (vs != null)
			{
				if (videoFadeTween != null) { videoFadeTween.cancel(); videoFadeTween = null; }
				vs.alpha = 0;
				videoFadeTween = FlxTween.num(0, 1, 0.25, {ease: FlxEase.sineOut}, function(v:Float) { vs.alpha = v; });
			}
			else
			{
				previewVideo.alpha = 0;
				FlxTween.tween(previewVideo, {alpha: 1}, 0.25, {ease: FlxEase.sineOut});
			}
			add(previewVideo);
			previewVideo.play(); // 构造函数只 load，不自动播放（同 PlayState 过场）
			return;
		}
		#end

		// 没有视频时显示 bigIcon 大图（仅 NovaFlareEngine/bigIcon 目录提供）
		showBigIcon(folder, c[1]);
	}

	function changeSelection(change:Int = 0)
	{
		FlxG.sound.play(Paths.sound('scrollMenu'), 0.4);
		do
		{
			curSelected = FlxMath.wrap(curSelected + change, 0, creditsStuff.length - 1);
		}
		while(unselectableCheck(curSelected));

		schedulePreview();

		var newColor:FlxColor = CoolUtil.colorFromString(creditsStuff[curSelected][4]);
		//trace('The BG color is: $newColor');
		if(newColor != intendedColor)
		{
			intendedColor = newColor;
			FlxTween.cancelTweensOf(bg);
			FlxTween.color(bg, 1, bg.color, intendedColor);
		}

		for (num => item in grpOptions.members)
		{
			item.targetY = num - curSelected;
			if(!unselectableCheck(num)) {
				item.alpha = 0.6;
				if (item.targetY == 0) {
					item.alpha = 1;
				}
			}
		}

		descText.text = creditsStuff[curSelected][2];
		if(descText.text.trim().length > 0)
		{
			descText.visible = descBox.visible = true;
			descText.y = FlxG.height - descText.height + offsetThing - 60;
	
			if(moveTween != null) moveTween.cancel();
			moveTween = FlxTween.tween(descText, {y : descText.y + 75}, 0.25, {ease: FlxEase.sineOut});
	
			descBox.setGraphicSize(Std.int(descText.width + 20), Std.int(descText.height + 25));
			descBox.updateHitbox();
		}
		else descText.visible = descBox.visible = false;
	}

	#if MODS_ALLOWED
	function pushModCreditsToList(folder:String)
	{
		var creditsFile:String = Paths.mods(folder + '/data/credits.txt');
		
		#if TRANSLATIONS_ALLOWED
		//trace('/data/credits-${ClientPrefs.data.basiclanguage}.txt');
		var translatedCredits:String = Paths.mods(folder + '/data/credits-${ClientPrefs.data.basiclanguage}.txt');
		#end

		if (#if TRANSLATIONS_ALLOWED (FileSystem.exists(translatedCredits) && (creditsFile = translatedCredits) == translatedCredits) || #end FileSystem.exists(creditsFile))
		{
			var firstarray:Array<String> = File.getContent(creditsFile).split('\n');
			for(i in firstarray)
			{
				var arr:Array<String> = i.replace('\\n', '\n').split("::");
				if(arr.length >= 5) arr.push(folder);
				creditsStuff.push(arr);
			}
			creditsStuff.push(['']);
		}
	}
	#end

	private function unselectableCheck(num:Int):Bool {
		var c:Array<String> = creditsStuff[num];
		return c.length <= 1 || rowMeta(c) == 'h2';
	}
}

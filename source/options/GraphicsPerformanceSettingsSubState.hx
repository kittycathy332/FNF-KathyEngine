package options;
import backend.AssetErrorOverlay;
import backend.GifAssets;
import com.yagp.Gif;
import flixel.util.FlxColor;
import flixel.math.FlxPoint;
import flixel.text.FlxText;
import shaders.SpeakiShadeShader;

class GraphicsPerformanceSettingsSubState extends BaseOptionsMenu
{
	var antialiasingOption:Int;
	var shadersOption:Int = -1; // 「着色器」选项索引：选中时 speaki 也进画面（跟抗锯齿同姿态）
	var arisDance:Int;
	var spkGif:objects.GifSprite = null;
	var spkGifShader:SpeakiShadeShader = null; // 着色器启用时给 speaki 挂的演示着色器（只作用于自身像素）
	// speaki 当前"展示态"对应的选项索引。键盘切换立即同步；移动端手指滑动期间保持不变，
	// 松手才同步到 curSelected——这样滑动经过各选项时 speaki 不会乱跑/变形/乱转。
	var spkGifSel:Int = 0;
	var spkGifTween:FlxTween;
	var spkGifSizeTween:FlxTween;
	var spkGifPokeTween:FlxTween;
	var arisTween:FlxTween; // 保留变量名兼容 changeSelection 里的 arisDance 逻辑
	var spkGifBaseScale:Float = 1;
	var spkGifTargetScale:Float = 1; // 当前静止目标 scale（240 或 400 对应的比例）
	var _pokeCooldown:Bool = false; // 用 Bool + 音频回调，和 OptionsState 一致
	var spkGifOriginCenter:FlxPoint = new FlxPoint();
	var spkGifOriginBR:FlxPoint = new FlxPoint(); // 右下角锚点（抗锯齿选中时）
	var spkGifLastOriginMode:String = 'center'; // 'center' | 'br'，用于判断是否需要补偿位置
	var speakiSounds:Array<String> = [
		'speaki/ahh', 'speaki/ahhww', 'speaki/baseo_full', 'speaki/baseo',
		'speaki/choayo_1', 'speaki/choayo_2', 'speaki/choayo_23', 'speaki/choayo_excited',
		'speaki/speaki_will_tryhard', 'speaki/speaki', 'speaki/spq_baseo',
		'speaki/wwaah_full', 'speaki/wwaahh'
	];
	var warningText:FlxText; // 警告文本变量

	public function new()
		{

		var option: Option;






		option = new Option(Language.get('gc_on_resume'),
			Language.get("gc_on_resume_desc"),
			'gcOnResume',
			BOOL);
		addOption(option);
		option = new Option(Language.get('fixed_timestep'),
			Language.get("fixed_timestep_desc"),
			'fixedTimestep',
			BOOL);
		addOption(option);


		option.onChange = function() {
			FlxG.fixedTimestep = ClientPrefs.data.fixedTimestep;
			trace("Fixed timestep changed to: " + FlxG.fixedTimestep);
		};

		// ===== 渲染质量（StageQuality） =====
		option = new Option(Language.get('stage_quality'),
			Language.get("stage_quality_desc"),
			'stageQuality',
			STRING,
			['LOW', 'MEDIUM', 'HIGH', 'BEST']);
		option.onChange = function() {
			FlxG.stage.quality = ClientPrefs.getStageQuality();
		};
		addOption(option);



		// ===== 低延迟 / 性能模式 =====
		option = new Option(Language.get('garbage_collector_name'),
			Language.get("garbage_collector_desc"),
			'garbageCollectorEnabled',
			BOOL);
		option.onChange = function() {
			// 变更后立即生效
			Main.applyGarbageCollectorSetting();
		};
		addOption(option);



	// PERCENT 类型设置
		option = new Option(Language.get('disable_per_note_scripts'),
			Language.get("disable_note_lua_desc"),
			'disableNoteLua',
			BOOL);
		addOption(option);
		option = new Option(Language.get('note_performance_optimization'),
			Language.get("note_optimization_desc"),
			'noteOptimization',
			BOOL);
		addOption(option);
		option = new Option(Language.get('note_object_pooling'),
			Language.get("note_pooling_desc"),
			'notePooling',
			BOOL);
		addOption(option);
		option = new Option(Language.get('flashing_lights'),
			Language.get("flashinglights_desc"),
			'flashing',
			BOOL);
		addOption(option);



		// 画面每拍缩放特效（标题界面 3%，主界面 1.5%）
		option = new Option(Language.get('camera_zooms'),
			Language.get("camerazooms_desc"),
			'camZooms',
			BOOL);
		addOption(option);
			option = new Option(Language.get('low_quality'),
				Language.get("low_quality_desc"),
				'lowQuality',
				BOOL);
			addOption(option);
			option = new Option(Language.get('anti_aliasing'),
				Language.get("antialiasing_desc"),
				'antialiasing',
				BOOL);
			option.onChange = onChangeAntiAliasing;
			addOption(option);


			antialiasingOption = optionsArray.length - 1;
			option = new Option(Language.get('shaders'),
				Language.get("shaders_desc"),
				'shaders',
				BOOL);
			option.onChange = onShadersChanged;
			addOption(option);
			shadersOption = optionsArray.length - 1;
			option = new Option(Language.get('gpu_caching'),
				Language.get("gpu_caching_desc"),
				'cacheOnGPU',
				BOOL);
			addOption(option);
			option = new Option(Language.get('playstate_pixel_perfect'),
				Language.get("playstate_pixel_perfect_desc"),
				'playStatePixelPerfect',
				BOOL);
			addOption(option);
			option = new Option(Language.get('optimized_note_loading'),
				Language.get("optimized_note_loading_desc"),
				'useOptimizedNoteLoading',
				STRING,
				['OFF', 'ON', 'AUTO']);
			addOption(option);



			#if !html5
			// 帧率设置（非HTML5平台）
			option = new Option(Language.get('framerate'),
				Language.get("framerate_desc"),
				'framerate',
				INT);
			addOption(option);


			arisDance = optionsArray.length - 1;
			final refreshRate:Int = FlxG.stage.application.window.displayMode.refreshRate;
			option.minValue = 20;
			option.maxValue = 1000;
			option.defaultValue = Std.int(FlxMath.bound(refreshRate, option.minValue, option.maxValue));
			option.displayFormat = '%v FPS';
			option.onChange = onChangeFramerate;
			#end
			option = new Option(Language.get('playstate_adaptive_width'),
				Language.get("playstate_adaptive_width_desc"),
				'playStateAdaptiveWidth',
				BOOL);
			addOption(option);



			// 制谱器分辨率跟随窗口
			option = new Option(Language.get('chart_editor_follow_window'),
				Language.get("chart_editor_follow_window_desc"),
				'chartEditorFollowWindow',
				BOOL);
			addOption(option);



			// 制谱器深浅色主题
			option = new Option(Language.get('splash_limit'),
				Language.get("splash_limit_desc"),
				'splashLimitEnabled',
				BOOL);
			addOption(option);
			option = new Option(Language.get('splash_limit_mode'),
				Language.get("splash_limit_mode_desc"),
				'splashLimitMode',
				STRING,
				['skip', 'replace']);
			option.valueLocalizations = [
				'skip'    => Language.get('splash_limit_mode_skip'),
				'replace' => Language.get('splash_limit_mode_replace')
			];
			option.defaultValue = 'replace';
			addOption(option);



			// Hold Cover 数量限制设置（与飞溅数量限制类似）
			option = new Option(Language.get('hold_cover_limit'),
				Language.get("hold_cover_limit_desc"),
				'holdCoverLimitEnabled',
				BOOL);
			addOption(option);
			option = new Option(Language.get('show_loading_screen'),
				Language.get("show_loading_screen_desc"),
				'loadingScreen',
				BOOL);
			addOption(option);
		option = new Option(Language.get('max_notes_spawned_frame'),
			Language.get("max_notes_per_frame_desc"),
			'maxNotesPerFrame',
			INT);
		option.scrollSpeed = 60;
		option.minValue = 0;
		option.maxValue = 300;
		option.changeValue = 5;
		option.decimals = 0;
		addOption(option);
			option = new Option(Language.get('spam_chart_mode'),
				Language.get("spam_chart_mode_desc"),
				'spamChartMode',
				STRING,
				['OFF', 'AUTO', 'ON']);
			option.valueLocalizations = [
				'OFF' => Language.get('spam_chart_mode_off'),
				'AUTO' => Language.get('spam_chart_mode_auto'),
				'ON' => Language.get('spam_chart_mode_on')
			];
			addOption(option);
			// 像素采样 LOD：高密度段同列每 K 屏幕像素只绘制一颗普通箭头（判定不受影响）
			option = new Option(Language.get('note_pixel_lod'),
				Language.get("note_pixel_lod_desc"),
				'notePixelLod',
				BOOL);
			addOption(option);
			option = new Option(Language.get('note_pixel_lod_spacing'),
				Language.get("note_pixel_lod_spacing_desc"),
				'notePixelLodSpacing',
				INT);
			option.minValue = 1;
			option.maxValue = 32;
			option.changeValue = 1;
			option.decimals = 0;
			option.displayFormat = '%v px';
			addOption(option);
			option = new Option(Language.get('max_splashes'),
				Language.get("max_splashes_desc"),
				'splashLimit',
				INT);
			option.minValue = 1;
			option.maxValue = 128;
			option.defaultValue = 16;
			option.displayFormat = '%v';
			addOption(option);



			// 飞溅超限处理模式：现状（达到上限则忽略）或 覆盖（销毁最早生成的那个再生成）
			option = new Option(Language.get('max_hold_covers'),
				Language.get("max_hold_covers_desc"),
				'holdCoverLimit',
				INT);
			option.minValue = 1;
			option.maxValue = 128;
			option.defaultValue = 10;
			option.displayFormat = '%v';
			addOption(option);



			// 资源加载线程数（默认 1 = 单线程；数值越大加载越并行，但更耗内存、低端机可能 OOM）
			option = new Option(Language.get('loading_threads'),
				Language.get("loading_threads_desc"),
				'loadingThreadCount',
				INT);
			option.minValue = 1;
			option.maxValue = 16;
			option.defaultValue = 1;
			option.displayFormat = '%v';
			addOption(option);

			// 脚本资源扫描预加载：把 Lua/HScript 里的字面量资源提前交给加载线程
			option = new Option(Language.get('script_asset_preload'),
				Language.get('script_asset_preload_desc'),
				'scriptAssetPreload',
				BOOL);
			addOption(option);

			// 使用预解码缓存：需先用工具页「Predecode Atlases」生成缓存才有效
			#if sys
			option = new Option(Language.getWithFallback('use_predecoded_cache', 'Use predecoded cache'),
				Language.getWithFallback('use_predecoded_cache_desc', 'Load pre-decoded textures from cache instead of decoding PNG each time. Generate cache in Tools first.'),
				'usePredecodedCache',
				BOOL);
			addOption(option);
			#end

			#if android
			// Android CPU 调度：默认只提优先级，避免无谓发热；大核绑定作为可选项
			option = new Option(Language.get('cpu_schedule_mode'),
				Language.get('cpu_schedule_mode_desc'),
				'cpuScheduleMode',
				STRING,
				['OFF', 'PRIORITY', 'BIG_CORES']);
			option.valueLocalizations = [
				'OFF' => Language.get('cpu_schedule_mode_off'),
				'PRIORITY' => Language.get('cpu_schedule_mode_priority'),
				'BIG_CORES' => Language.get('cpu_schedule_mode_big_cores')
			];
			option.onChange = function() android.CpuScheduler.refresh();
			addOption(option);
			#end

			// 是否显示进入歌曲时的加载界面
		option = new Option(Language.get('batch_compact_notes'),
			Language.get("batch_compact_notes_desc"),
			'batchCompactNotes',
			BOOL);
		addOption(option);
		option = new Option(Language.get('hide_missed_notes_cull'),
			Language.get("hide_missed_notes_desc"),
			'hideMissedNotes',
			BOOL);
		addOption(option);


			// 图片资源加载失败时，就地显示「L 形角标 + 缺失路径」占位标记






			super();

			// spkGif（在 super() 后 add，确保在 BaseOptionsMenu 选项层之上）
			// 复用主设置界面的 minispeaki.gif（GifAssets 已缓存 → cache hit 秒开）
			// attach 后用第一帧渲染静态位图，然后 dispose GIF 播放器——零帧播放开销
			spkGif = new objects.GifSprite(0, 0);
			spkGif.disposeGifOnDestroy = false;
			spkGif.antialiasing = ClientPrefs.data.antialiasing;
			spkGif.scrollFactor.set();
			spkGif.visible = false;
			add(spkGif);
			spkGifSel = curSelected; // 初始展示态与当前选中项一致

			GifAssets.load('assets/shared/images/gifs/minispeaki.gif', function(gif:Gif) {
					if (spkGif == null || !spkGif.exists) return;
					spkGif.attachGif(gif);
					spkGif.setGraphicSize(400);
					spkGifBaseScale = spkGif.scale.x;
					var isSpecial:Bool = isSpeakiSpecial(spkGifSel);
					var initSize:Float = (arisDance == spkGifSel) ? 240 : 400;
					if (initSize != 400)
						spkGif.setGraphicSize(initSize);
					spkGif.updateHitbox(); // centerOrigin() 默认居中

					// 预存两种锚点位置（基于原始帧，不随缩放变）
					spkGifOriginCenter.set(spkGif.frameWidth / 2, spkGif.frameHeight / 2);
					spkGifOriginBR.set(spkGif.frameWidth, spkGif.frameHeight);

					// 根据当前展示态设定初始锚点
					setSpkGifOrigin(spkGifSel);

					// 初始静止位置（按当前 origin 修正，与 changeSelection 保持一致）
					var ts:Float = spkGif.scale.x;
					spkGifTargetScale = ts;
					spkGif.x = spkGifRestX(isSpecial ? 800 : 1560, ts);
					spkGif.y = spkGifRestY(ts);
					spkGif.alpha = 0;
					spkGif.visible = true;
					applySpeakiShade();
					FlxTween.tween(spkGif, {alpha: 0.9}, 0.5, {ease: FlxEase.quadOut});
				});

			// 初始化警告文本
			warningText = new FlxText(0, 50, FlxG.width - 40, "", 24);
			warningText.setFormat(Paths.font(Language.get('game_font')), 32, FlxColor.YELLOW, RIGHT, FlxTextBorderStyle.OUTLINE, FlxColor.BLACK);
			warningText.visible = false;
			warningText.alpha = 0.8; // 添加透明度
			add(warningText); // 确保在最上层
		}

	// 哪些选项需要 speaki 滑进画面：帧率（旋转）、抗锯齿、着色器（后两者同姿态）
	private function isSpeakiSpecial(sel:Int):Bool
	{
		return arisDance == sel || antialiasingOption == sel || shadersOption == sel;
	}

	// 根据 ClientPrefs.data.shaders 给 speaki 挂/摘演示着色器。
	// 着色器只处理 sprite 自身像素（透明区域不会被染色），所以不会像叠加渐变图那样露出矩形色块。
	private function applySpeakiShade():Void
	{
		if (spkGif == null || !spkGif.exists) return;

		if (ClientPrefs.data.shaders)
		{
			if (spkGifShader == null)
			{
				spkGifShader = new SpeakiShadeShader();
				// 构造完成后 uniform 字段才由 ShaderMacro/OpenFL 建好，这里初始化流光时间
				spkGifShader.uTime.value = [0.0];
			}
			spkGif.shader = spkGifShader;
		}
		else
		{
			spkGif.shader = null;
		}
	}

	// 「着色器」选项值变更回调：实时切换 speaki 的着色效果
	function onShadersChanged()
	{
		applySpeakiShade();
	}

	// 移动端手指滑动松手后：把 speaki 展示态同步到尘埃落定的选中项，
	// 走与键盘切换相同的完整联动（大小/锚点/位置/旋转一次性切换到位）。
	override function onTouchSelectionSettled(selected:Int):Void
	{
		// 滑动后仍停在原来那一项（只是随手拖了一下）：不做联动，
		// 否则每次松手都会重播一次 squash 动画，看起来像是 speaki 莫名变扁。
		if (selected == spkGifSel) return;

		spkGifSel = selected;
		updateSpeakiForSelection();
	}

	// 根据 spkGifSel 更新 speaki 的大小/锚点/位置（键盘切换与触摸松手共用）
	private function updateSpeakiForSelection():Void
	{
		if (spkGif == null || !spkGif.exists) return;

		setSpkGifOrigin(spkGifSel);

		var isSpecial:Bool = isSpeakiSpecial(spkGifSel);
		var targetSize:Float = (arisDance == spkGifSel) ? 240 : 400;
		var targetScale:Float = spkGifBaseScale * (targetSize / 400);
		spkGifTargetScale = targetScale;

		var targetX:Float = spkGifRestX(isSpecial ? 800 : 1560, targetScale);
		var targetY:Float = spkGifRestY(targetScale);

		if (spkGifTween != null) { spkGifTween.cancel(); spkGifTween.destroy(); spkGifTween = null; }
		if (spkGifSizeTween != null) { spkGifSizeTween.cancel(); spkGifSizeTween.destroy(); spkGifSizeTween = null; }
		if (spkGifPokeTween != null) { spkGifPokeTween.cancel(); spkGifPokeTween.destroy(); spkGifPokeTween = null; }

		spkGifTween = FlxTween.tween(spkGif, {x: targetX, y: targetY}, 0.45, {
			ease: FlxEase.quadOut,
			onComplete: function(twn:FlxTween) { if (spkGifTween == twn) spkGifTween = null; }
		});

		spkGif.scale.y *= 0.6;
		spkGifSizeTween = FlxTween.tween(spkGif.scale, {
			x: targetScale, y: targetScale
		}, 0.45, {
			ease: FlxEase.backOut,
			onComplete: function(_) { spkGifSizeTween = null; }
		});
	}

	function onChangeAntiAliasing()
	{
		for (sprite in members)
		{
			var sprite:FlxSprite = cast sprite;
			if(sprite != null && (sprite is FlxSprite) && !(sprite is FlxText)) {
				sprite.antialiasing = ClientPrefs.data.antialiasing;
			}
		}
	}

	function onChangeFramerate()
	{
		// update 必须先于 draw 设置，避免 Flixel 的"draw 不能高于 update"警告
		FlxG.updateFramerate = ClientPrefs.data.framerate;
		FlxG.drawFramerate = ClientPrefs.data.framerate;
	}

	override function destroy()
	{
		if (spkGifTween != null)
		{
			spkGifTween.cancel();
			spkGifTween.destroy();
			spkGifTween = null;
		}
		if (spkGifSizeTween != null)
		{
			spkGifSizeTween.cancel();
			spkGifSizeTween.destroy();
			spkGifSizeTween = null;
		}
		if (spkGifPokeTween != null)
		{
			spkGifPokeTween.cancel();
			spkGifPokeTween.destroy();
			spkGifPokeTween = null;
		}
		if (arisTween != null)
		{
			arisTween.cancel();
			arisTween.destroy();
			arisTween = null;
		}
		
		if (spkGifShader != null)
		{
			if (spkGif != null) spkGif.shader = null;
			spkGifShader = null;
		}
		if (spkGif != null)
		{
			spkGif.destroy();
			spkGif = null;
		}
		
		super.destroy();
	}

	// 计算 spkGif 的静止位置。
	// Flixel 的渲染公式：渲染后左上角 = x + (1 - scale) * (origin - frame/2)
	// 所以以「中心锚点下的 x」为基准（baseX），再按当前 origin 偏离中心的量做修正，
	// 保证切换锚点后 sprite 的视觉位置一致（不会因 origin 变化而跳动/偏移）。
	private function spkGifRestX(baseX:Float, targetScale:Float):Float
	{
		var originDeltaX:Float = spkGif.origin.x - spkGif.frameWidth * 0.5;
		return baseX - (1 - targetScale) * originDeltaX;
	}

	private function spkGifRestY(targetScale:Float):Float
	{
		var originDeltaY:Float = spkGif.origin.y - spkGif.frameHeight * 0.5;
		var baseY:Float = (FlxG.height - spkGif.frameHeight * targetScale) * 0.5;
		return baseY - (1 - targetScale) * originDeltaY;
	}

	// 根据选中项切换锚点：FPS → 居中，抗锯齿 → 右下角，其他 → 居中（默认）
	private function setSpkGifOrigin(selIndex:Int):Void
	{
		if (spkGif == null || !spkGif.exists) return;

		// 抗锯齿与着色器共用"右下角锚点"姿态；帧率仍是居中旋转
		var wantBR:Bool = (antialiasingOption == selIndex) || (shadersOption == selIndex);
		var newMode:String = wantBR ? 'br' : 'center';
		if (newMode == spkGifLastOriginMode) return; // 没变就跳过

		// 切换前记住旧 origin
		var oldOx:Float = spkGif.origin.x;
		var oldOy:Float = spkGif.origin.y;

		// 切换 origin
		spkGif.origin.set(wantBR ? spkGifOriginBR.x : spkGifOriginCenter.x,
						  wantBR ? spkGifOriginBR.y : spkGifOriginCenter.y);
		spkGifLastOriginMode = newMode;

		// 切换瞬间补偿 x/y，避免视觉跳变（左上角不变）：
		// newTL = oldTL → x += (oldOrigin - newOrigin) * (1 - scale)
		var s:Float = spkGif.scale.x;
		spkGif.x += (oldOx - spkGif.origin.x) * (1 - s);
		spkGif.y += (oldOy - spkGif.origin.y) * (1 - s);
	}

	override function changeSelection(change:Int = 0, skipRefresh:Bool = false, skipDesc:Bool = false)
	{
		// 键盘/虚拟键切换：立即把展示态同步到新选中项并启动完整联动。
		// 移动端手指滑动不经过这里（基类直接改 curSelected），改由 onTouchSelectionSettled 松手同步。
		super.changeSelection(change, skipRefresh, skipDesc);
		spkGifSel = curSelected;
		updateSpeakiForSelection();
	}

	// 点击触发的戳戳动画：固定基准 scale + speaki 音效 + 音频结束冷却 + 与 sizeTween 互斥
	private function pokeSpkGif():Void
	{
		if (_pokeCooldown || spkGif == null || !spkGif.visible || !spkGif.exists) return;
		_pokeCooldown = true;

		// poke 和 sizeTween 互斥：pok ing 时取消正在进行的 size 过渡
		if (spkGifSizeTween != null) { spkGifSizeTween.cancel(); spkGifSizeTween.destroy(); spkGifSizeTween = null; }
		if (spkGifPokeTween != null) { spkGifPokeTween.cancel(); spkGifPokeTween.destroy(); }

		// 固定基准 scale（由 changeSelection 更新，poke 只读不写，永远不会变形）
		var s:Float = spkGifTargetScale;

		// 同时 squash x 和 y，保持比例一致（因为 origin 已居中，缩放围绕中心）
		spkGif.scale.set(s * 0.6, s * 0.6);
		spkGifPokeTween = FlxTween.tween(spkGif.scale, { x: s, y: s }, 0.45, {
			ease: FlxEase.quadOut,
			onComplete: function(_) { spkGifPokeTween = null; }
		});

		// 随机播放 speaki 语音（和 OptionsState 侧 Gif 相同音效）
		var key:String = speakiSounds[FlxG.random.int(0, speakiSounds.length - 1)];
		var snd = FlxG.sound.play(Paths.sound(key));
		if (snd != null)
			snd.onComplete = function() { _pokeCooldown = false; };
		else
			_pokeCooldown = false; // 音频加载失败也解除冷却
	}

	override function update(elapsed:Float)
	{
		super.update(elapsed);

		// 演示着色器开启时推进流光时间（关闭时着色器未挂载，无需更新）
		if (spkGifShader != null && ClientPrefs.data.shaders)
			spkGifShader.uTime.value[0] += elapsed;

		// spkGif 旋转：展示态是 FPS 选项时持续旋转（angle 保持 0~360 不累积），其他选项最多转半圈归位。
		// 用 spkGifSel 而非 curSelected：移动端手指滑动过程中展示态冻结，松手才切换，避免边滑边乱转。
		if (spkGif != null && spkGif.exists)
		{
			if (arisDance == spkGifSel)
				spkGif.angle = (spkGif.angle + 1) % 360;
			else
			{
				// 先把 angle 规范到 -180~180，再 lerp 到 0
				var a:Float = spkGif.angle % 360;
				if (a > 180) a -= 360;
				else if (a < -180) a += 360;
				spkGif.angle = FlxMath.lerp(0, a, Math.exp(-elapsed * 6));
			}

			// 点击 spkGif → 戳戳弹跳
			if (FlxG.mouse.justPressed && FlxG.mouse.overlaps(spkGif))
				pokeSpkGif();

			#if mobile
			// 移动端触摸也触发
			for (touch in FlxG.touches.list)
			{
				if (touch.justPressed && touch.overlaps(spkGif))
				{
					pokeSpkGif();
					break;
				}
			}
			#end
		}

		#if !html5
		final showWarning:Bool = curSelected == arisDance && 
			(ClientPrefs.data.framerate < 60 || ClientPrefs.data.framerate > 240);

		final isCritical:Bool = curSelected == arisDance && ClientPrefs.data.framerate > 480;

		warningText.visible = showWarning || isCritical;
		if (isCritical) {
			warningText.text = Language.get("fps_warning_2");
			warningText.color = FlxColor.RED;
		} else if (showWarning) {
			warningText.text = Language.get("fps_warning_1");
			warningText.color = FlxColor.YELLOW;
		}
		#end
	}
}

package options;

/**
 * SPAMCHART 设置 —— 从「画面与性能」拆出的高密度谱面 / SPAM 专用子界面。
 * 收纳 SPAM 特调、单帧生成预算、音符像素采样、帧末批量 Compact、错过音符剔除。
 * 只搬 new Option(...) 及其参数，存档字段与选项 key 保持不变。
 */
class SpamchartSettingsSubState extends BaseOptionsMenu
{
	public function new()
	{
		title = Language.get('spamchart_menu');
		rpcTitle = 'SPAMCHART Settings Menu';

		var option:Option;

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

		super();
	}
}

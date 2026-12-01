package states.editors.content;

import haxe.io.Path;
import flixel.util.FlxDestroyUtil;
import flash.net.FileFilter;

import backend.StageData;
import backend.Language;
import backend.Paths;
import backend.ui.PsychUIButton;
import backend.ui.PsychUIRadioGroup;
import backend.ui.PsychUICheckBox;
import backend.ui.PsychUIEventHandler;
import states.editors.content.FileDialogHandler;
#if android
import mobile.backend.AndroidFilePicker;
#end

class PreloadListSubState extends MusicBeatSubstate implements PsychUIEvent
{
	var lockedList:Array<String>;
	var preloadList:Map<String, LoadFilters>;
	var preloadListKeys:Array<String> = [];
	var saveCallback:Map<String, LoadFilters>->Void;
	var _pendingClose:Bool = false;
	public function new(saveCallback:Map<String, LoadFilters>->Void, locked:Array<String> = null, list:Map<String, LoadFilters> = null)
	{
		this.saveCallback = saveCallback;
		lockedList = (lockedList != null) ? locked : [];
		preloadList = (list != null) ? list : [];
		
		for (k => v in preloadList)
			preloadListKeys.push(k);

		super();
	}

	var outputTxt:FlxText;
	var fileDialog:FileDialogHandler = new FileDialogHandler();
	var radioGrp:PsychUIRadioGroup;
	
	var removeButton:PsychUIButton;
	var lqCheckBox:PsychUICheckBox;
	var hqCheckBox:PsychUICheckBox;
	var smCheckBox:PsychUICheckBox;
	override function create()
	{
		cameras = [FlxG.cameras.list[FlxG.cameras.list.length - 1]];
		var bg:FlxSprite = new FlxSprite().makeGraphic(1, 1, FlxColor.BLACK);
		bg.alpha = 0.8;
		bg.scale.set(520, 520);
		bg.updateHitbox();
		bg.screenCenter();
		bg.cameras = cameras;
		add(bg);

		var titleText:FlxText = new FlxText(0, bg.y + 30, 400, Language.get('stage_editor_preload_title'), 24);
		titleText.setFormat(Paths.font(Language.get('uitab_font')), 24, FlxColor.WHITE, CENTER);
		titleText.borderStyle = OUTLINE_FAST;
		titleText.borderColor = FlxColor.BLACK;
		titleText.borderSize = 2;
		titleText.screenCenter(X);
		titleText.alignment = CENTER;
		titleText.cameras = cameras;
		add(titleText);

		var btn:PsychUIButton = new PsychUIButton(bg.x + bg.width - 40, bg.y, Language.get('stage_editor_preload_remove'), function() { _pendingClose = true; }, 40);
		btn.cameras = cameras;
		add(btn);
		
		outputTxt = new FlxText(24, 640, 800, '', 24);
		outputTxt.setFormat(Paths.font(Language.get('uitab_font')), 24, FlxColor.WHITE, CENTER);
		outputTxt.borderStyle = OUTLINE_FAST;
		outputTxt.borderColor = FlxColor.BLACK;
		outputTxt.borderSize = 2;
		outputTxt.cameras = cameras;
		outputTxt.alpha = 0;
		add(outputTxt);

		removeButton = new PsychUIButton(0, 0, Language.get('stage_editor_preload_remove'), function()
		{
			if(radioGrp.checked < 0) return;

			var name:String = getCurCheckedName();
			if(!preloadList.exists(name)) return;

			preloadList.remove(name);
			preloadListKeys.remove(name);
			radioGrp.labels = preloadListKeys;
			updateButtons();
		}, 20);
		removeButton.cameras = cameras;
		removeButton.normalStyle.bgColor = FlxColor.RED;
		removeButton.normalStyle.textColor = FlxColor.WHITE;
		add(removeButton);

		function updateFilters()
		{
			var name:String = getCurCheckedName();
			if(!preloadList.exists(name)) return;

			var filters:LoadFilters = 0;
			if(lqCheckBox.checked) filters |= LOW_QUALITY;
			if(hqCheckBox.checked) filters |= HIGH_QUALITY;
			if(smCheckBox.checked) filters |= STORY_MODE;
			preloadList.set(name, filters);
		}
		lqCheckBox = new PsychUICheckBox(bg.x + bg.width - 100, bg.y + bg.height - 130, Language.get('stage_editor_preload_low_qual'), 0, updateFilters);
		hqCheckBox = new PsychUICheckBox(lqCheckBox.x, lqCheckBox.y + 22, Language.get('stage_editor_preload_high_qual'), 0, updateFilters);
		smCheckBox = new PsychUICheckBox(hqCheckBox.x, hqCheckBox.y + 22, Language.get('stage_editor_preload_story_mode'), 0, updateFilters);
		lqCheckBox.cameras = cameras;
		hqCheckBox.cameras = cameras;
		smCheckBox.cameras = cameras;
		add(lqCheckBox);
		add(hqCheckBox);
		add(smCheckBox);

		radioGrp = new PsychUIRadioGroup(bg.x + 60, bg.y + 80, preloadListKeys, 25, 15, false, 280);
		radioGrp.cameras = cameras;
		add(radioGrp);

		removeButton.x = radioGrp.x - 30;

		function addToList(path:Path, isFolder:Bool)
		{
			var exePath:String = Sys.getCwd().replace('\\', '/');
			#if (android || ios)
			var externalPath = StorageUtil.getExternalStorageDirectory();
			#end
			if(path.dir.startsWith(exePath) #if (android || ios) || path.dir.startsWith(externalPath) #end)
			{
				var pathStr:String = #if (android || ios) path.dir.startsWith(externalPath) ? path.dir.substr(externalPath.length) : path.dir.substr(exePath.length) #else path.dir.substr(exePath.length) #end;
				var split:Array<String> = pathStr.split('/');
				switch(split[0])
				{
					case 'assets', 'mods':
						for (i in 1...3)
						{
							switch(split[i])
							{
								case 'sounds', 'music', 'songs', 'images':
									split.shift();
									if(i == 2) split.shift();

									pathStr = split.join('/') + '/' + path.file;
									if(isFolder && !pathStr.endsWith('/')) pathStr += '/';

									if(!lockedList.contains(pathStr))
									{
										preloadList.set(pathStr, LOW_QUALITY|HIGH_QUALITY);
										preloadListKeys.push(pathStr);
										radioGrp.labels = preloadListKeys;
										showOutput(Language.get('stage_editor_preload_file_added', [pathStr]));
								}
								else showOutput(Language.get('stage_editor_preload_already_preloaded'), true);
									return;
							}
						}
						showOutput(Language.get('stage_editor_preload_must_be_images_music'), true);
					default:
						showOutput(Language.get('stage_editor_preload_must_be_assets_mods'), true);
				}
			}
			else showOutput(Language.get('stage_editor_preload_not_inside_engine'), true);
		}

		#if !ios
		var loadFileBtn:PsychUIButton = new PsychUIButton(0, bg.y + bg.height - 40, Language.get('stage_editor_preload_load_file'), function()
		{
			#if android
			// Android：desktop 的 FileReference 走不通，而且 FileDialogHandler.open 只按文本读，
			// 二进制资源会被读坏。这里直接用 SAF 拿字节，落到 mods/images 或 mods/sounds 再登记。
			AndroidFilePicker.pickBytes(null, function(bytes:haxe.io.Bytes, name:String)
			{
				if(bytes == null || name == null || name.length == 0) return;
				var dot:Int = name.lastIndexOf('.');
				var ext:String = dot < 0 ? '' : name.substr(dot + 1).toLowerCase();
				var folder:String = null;
				switch(ext)
				{
					case 'png', 'xml', 'json', 'txt': folder = 'images/';
					case 'ogg', 'mp3', 'wav': folder = 'sounds/';
					default:
						showOutput(Language.get('stage_editor_preload_unsupported_ext', [ext]), true);
						return;
				}
				var dir:String = Paths.mods(folder);
				sys.FileSystem.createDirectory(dir);
				var dest:String = dir + name;
				try
				{
					sys.io.File.saveBytes(dest, bytes);
				}
				catch (e:Dynamic)
				{
					showOutput(Language.get('stage_editor_preload_not_inside_engine'), true);
					return;
				}
				addToList(new Path(dest.replace('\\', '/')), false);
			});
			return;
			#elseif ios
			// iOS：内置列表选 StorageUtil 根里的资源，路径本来就落在 mods/ 或 assets/，直接登记
			MobileFilePicker.onDone = function(path:String, data:String)
			{
				if (path == null) return;
				var p:Path = new Path(path.replace('\\', '/'));
				var ext:String = p.ext == null ? '' : p.ext.toLowerCase();
				switch(ext)
				{
					case 'png', 'xml', 'json', 'txt', 'ogg', 'mp3', 'wav':
						addToList(p, false);
					default:
						showOutput(Language.get('stage_editor_preload_unsupported_ext', [ext]), true);
				}
			};
			if (!MobileFilePicker.pick(MobileFilePicker.MODE_OPEN, null, Language.get('stage_editor_preload_load_file'), 'png,xml,json,txt,ogg,mp3,wav'))
				showOutput(Language.get('stage_editor_preload_not_inside_engine'), true);
			return;
			#end

			if(!fileDialog.completed) return;
			
			fileDialog.open(null, Language.get('stage_editor_file_dialog_load_image'), [#if !mac new FileFilter('Image/Audio', '*.png;*.ogg') #end], function()
			{
				var path:Path = new Path(fileDialog.path.replace('\\', '/'));
	
				var ext:String = path.ext;
				if(ext != null) ext = ext.toLowerCase();
	
				switch(ext)
				{
					case 'png', 'ogg':
						addToList(path, false);
					default:
						showOutput(Language.get('stage_editor_preload_unsupported_ext', [ext]), true);
				}
			});
		});
		loadFileBtn.screenCenter(X);
		loadFileBtn.cameras = cameras;
		loadFileBtn.x -= 120;
		add(loadFileBtn);

		var loadFolderBtn:PsychUIButton = new PsychUIButton(0, bg.y + bg.height - 40, Language.get('stage_editor_preload_load_folder'), function()
		{
			if(!fileDialog.completed) return;

			fileDialog.openDirectory(Language.get('stage_editor_file_dialog_load_folder'), function()
			{
				addToList(new Path(fileDialog.path.replace('\\', '/')), true);
			});
		});
		loadFolderBtn.screenCenter(X);
		loadFolderBtn.cameras = cameras;
		add(loadFolderBtn);
		#end

		var saveBtn:PsychUIButton = new PsychUIButton(0, bg.y + bg.height - 40, Language.get('stage_editor_save'), function()
		{
			if(!fileDialog.completed) return;

			if(saveCallback != null) saveCallback(preloadList);
			_pendingClose = true;
		});
		saveBtn.screenCenter(X);
		saveBtn.cameras = cameras;
		#if !ios
		saveBtn.x += 120;
		#end
		saveBtn.normalStyle.bgColor = FlxColor.GREEN;
		saveBtn.normalStyle.textColor = FlxColor.WHITE;
		add(saveBtn);

		updateButtons();
		super.create();
	}

	override function update(elapsed:Float)
	{
		if(!active) return;

		super.update(elapsed);

		if(_pendingClose)
		{
			_pendingClose = false;
			close();
			return;
		}

		outputTime = Math.max(0, outputTime - elapsed);
		outputTxt.alpha = outputTime;
		if(!fileDialog.completed) return;
			
		if(controls.BACK)
		{
			_pendingClose = true;
		}
		
		var checked:PsychUIRadioItem = radioGrp.checkedRadio;
		if(checked != null)
			removeButton.y = checked.y - 1;
	}

	public function UIEvent(id:String, sender:Dynamic)
	{
		//trace(id, sender);
		switch(id)
		{
			case PsychUIRadioGroup.CLICK_EVENT:
				updateButtons();
		}
	}

	function updateButtons()
	{
		var checked:PsychUIRadioItem = radioGrp.checkedRadio;
		if(checked != null)
		{
			var filters:LoadFilters = getCurLoadFilters();
			lqCheckBox.checked = (filters & LOW_QUALITY == LOW_QUALITY);
			hqCheckBox.checked = (filters & HIGH_QUALITY == HIGH_QUALITY);
			smCheckBox.checked = (filters & STORY_MODE == STORY_MODE);
		}

		var vis:Bool = (checked != null);
		removeButton.visible = removeButton.active = vis;
		lqCheckBox.visible = lqCheckBox.active = vis;
		hqCheckBox.visible = hqCheckBox.active = vis;
		smCheckBox.visible = smCheckBox.active = vis;
	}

	inline function getCurLoadFilters():LoadFilters
	{
		return (radioGrp.checkedRadio != null) ? preloadList.get(getCurCheckedName()) : 0;
	}

	inline function getCurCheckedName():String
	{
		return (radioGrp.checkedRadio != null) ? radioGrp.checkedRadio.text.text : '';
	}
	
	var outputTime:Float = 0;
	function showOutput(txt:String, isError:Bool = false)
	{
		outputTxt.color = isError ? FlxColor.RED : FlxColor.WHITE;
		outputTxt.text = txt;
		outputTime = 3;
		
		if(isError) FlxG.sound.play(Paths.sound('cancelMenu'), 0.4);
		else FlxG.sound.play(Paths.sound('scrollMenu'), 0.4);
	}
	
	override function close():Void
	{
		super.close();
	}

	override function destroy()
	{
		fileDialog = FlxDestroyUtil.destroy(fileDialog);
		super.destroy();
	}
}

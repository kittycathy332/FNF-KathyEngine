package backend.midi;

import haxe.io.Bytes;
import lime.ui.FileDialog;
import lime.ui.FileDialogType;

/**
 *  跨平台的 MIDI 文件选择器。
 *
 *  - 桌面：lime 原生文件对话框，直接拿到字节流
 *  - Android：系统 SAF / Documents UI（可访问下载、Drive 等任意位置）
 *  - HTML5：浏览器 <input type="file"> + FileReader
 *  - iOS：项目现有能力里没有原生文档选择器，返回 false（可后续补 UIDocumentPicker）
 *
 *  返回的 Bytes 可以直接喂给 MidiPlayer：
 *    MidiFilePicker.pick(function(bytes, name) {
 *        var player = new MidiPlayer(bytes);
 *        player.play();
 *    });
 */
class MidiFilePicker
{
	/**
	 *  @param mimeType Android 下的 MIME 过滤；传 null 表示不限类型（选音色库用）。
	 *         注意：Haxe 的可选参数默认值是按 null 判断生效的，所以这里的默认值必须是 null，
	 *         否则调用方显式传 null 也会被当成默认值 "audio/midi"，.sf2 会被过滤掉。
	 */
	public static function pick(?onPicked:Bytes->String->Void, ?onCancel:Void->Void, ?onError:Void->Void, ?mimeType:String = null,
			?desktopFilter:String = "*.mid;*.midi", ?accept:String = ".mid,.midi,audio/midi,audio/x-midi"):Bool
	{
		#if android
		// 显式给 "*/*"：比把 null 丢给 JNI 更稳
		return pickAndroid(onPicked, onCancel, onError, mimeType == null ? "*/*" : mimeType);
		#elseif (js && html5)
		return pickHtml5(onPicked, onCancel, onError, accept);
		#elseif desktop
		return pickDesktop(onPicked, onCancel, onError, desktopFilter);
		#else
		if (onError != null) onError();
		return false;
		#end
	}

	#if android
	/**
	 * 音频播放器专用入口（仅 Android）：走无 16MB 上限的流式复制路径，
	 * 回调拿到的是可直接解码的本地文件路径。桌面/HTML5 直接用 pick()。
	 *
	 * @param onPicked (本地路径, 显示名)
	 * @param onError  (错误原因)
	 * @param onCancel 用户取消
	 */
	public static function pickAudio(?onPicked:String->String->Void, ?onCancel:Void->Void, ?onError:String->Void, ?mimeType:String = null):Bool
	{
		return mobile.backend.AndroidFilePicker.pickAudioFile(
			mimeType == null ? "audio/*" : mimeType,
			onPicked,
			onError,
			onCancel);
	}
	#end

	#if android
	static function pickAndroid(onPicked:Bytes->String->Void, onCancel:Void->Void, onError:Void->Void, mimeType:String):Bool
	{
		return mobile.backend.AndroidFilePicker.pickBytes(mimeType, function(bytes:Bytes, name:String)
		{
			if (bytes == null)
			{
				if (onCancel != null) onCancel();
				return;
			}
			if (onPicked != null) onPicked(bytes, name != null ? name : "picked.mid");
		});
	}
	#end

	#if desktop
	static function pickDesktop(onPicked:Bytes->String->Void, onCancel:Void->Void, onError:Void->Void, ?filter:String):Bool
	{
		var dialog = new FileDialog();
		// 用 browse + onSelect 而不是 open：open 只回传内容，拿不到路径，
		// 界面上就只能显示固定占位的文件名。browse 给的是完整路径，自己读一次即可。
		dialog.onSelect.add(function(path:String)
		{
			try
			{
				var bytes = sys.io.File.getBytes(path);
				if (onPicked != null)
					onPicked(bytes, haxe.io.Path.withoutDirectory(path));
			}
			catch (e:Dynamic)
			{
				if (onError != null)
					onError();
			}
		});
		dialog.onCancel.add(function()
		{
			if (onCancel != null)
				onCancel();
		});

		// macOS 的 tiny filedialog 对 filter 支持不稳定，直接不过滤。
		var useFilter = #if mac null #else filter #end;
		var opened = dialog.browse(FileDialogType.OPEN, useFilter, null, "选择文件");
		if (!opened && onError != null)
			onError();
		return opened;
	}
	#end

	#if (js && html5)
	static function pickHtml5(onPicked:Bytes->String->Void, onCancel:Void->Void, onError:Void->Void, ?accept:String):Bool
	{
		var input:js.html.InputElement = cast js.Browser.document.createElement("input");
		input.type = "file";
		input.accept = accept == null ? ".mid,.midi,audio/midi,audio/x-midi" : accept;
		input.style.display = "none";
		js.Browser.document.body.appendChild(input);

		function cleanup():Void
		{
			if (input.parentNode != null)
				input.parentNode.removeChild(input);
		}

		input.onchange = function(_)
		{
			var files = input.files;
			if (files == null || files.length == 0)
			{
				cleanup();
				if (onCancel != null) onCancel();
				return;
			}

			var file = files[0];
			var reader = new js.html.FileReader();
			reader.onload = function(_)
			{
				cleanup();
				var buffer:js.lib.ArrayBuffer = cast reader.result;
				var view = new js.lib.Uint8Array(buffer);
				var bytes = Bytes.alloc(view.length);
				for (i in 0...view.length)
					bytes.set(i, view[i]);
				if (onPicked != null) onPicked(bytes, file.name);
			};
			reader.onerror = function(_)
			{
				cleanup();
				if (onError != null) onError();
			};
			reader.readAsArrayBuffer(file);
		};

		input.click();
		return true;
	}
	#end
}

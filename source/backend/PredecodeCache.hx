package backend;

/**
 * 预解码图集缓存。
 *
 * 目的：把 PNG 解码工作提前到用户主动触发的"预解码"工具里，运行时只做
 * zlib 解压（hxcpp 原生 inflate，批量而非逐行），跳过 Lime ndll 里缓慢的
 * libpng 逐行解码。像素级无损。
 *
 * 缓存文件格式（二进制）：
 *   magic  4B  'PKC1'
 *   ver    2B  uint16  缓存格式版本（CACHE_VERSION）
 *   w      4B  uint32
 *   h      4B  uint32
 *   srcSz  8B  int64   源文件字节数
 *   srcMt  8B  int64   源文件修改时间（毫秒）
 *   rawLen 8B  int64   解压后 RGBA 字节数（应为 w*h*4）
 *   cmpLen 8B  int64   压缩数据字节数
 *   data   ... zlib 压缩的 RGBA 像素
 *
 * 失效校验：引擎版本（目录名）+ 源文件 size + mtime 双重校验。
 * 任何读取/解压失败都必须返回 null，由调用方回退原解码路径。
 */
#if sys
class PredecodeCache
{
	// 缓存格式版本。改了打包布局就 +1，旧缓存自动失效。
	public static inline var CACHE_VERSION:Int = 1;

	// 引擎版本串，进入缓存目录名。Lime 升级/改了解码路径时可整体失效。
	static var _engineTag:String = null;

	static var _rootCache:String = null;

	/** 缓存根目录（不含引擎版本子目录） */
	public static function getCacheRoot():String
	{
		if (_rootCache != null) return _rootCache;
		var base:String =
			#if android
				(mobile.backend.StorageUtil.getExternalStorageDirectory() + 'cache/')
			#elseif ios
				(lime.system.System.documentsDirectory + '/cache/')
			#else
				(Sys.getCwd() + 'cache/')
			#end
		;
		_rootCache = base;
		return base;
	}

	/** 当前引擎版本 tag（优先用 Main 里的版本串，取不到用编译日期兜底） */
	static function engineTag():String
	{
		if (_engineTag != null) return _engineTag;
		var v:String = 'v' + CACHE_VERSION;
		#if android
		v += '-android';
		#elseif ios
		v += '-ios';
		#elseif windows
		v += '-win';
		#elseif linux
		v += '-linux';
		#elseif mac
		v += '-mac';
		#else
		v += '-sys';
		#end
		_engineTag = v;
		return v;
	}

	/** 带引擎版本的实际缓存目录 */
	public static function getCacheDir():String
	{
		return getCacheRoot() + 'predecode_' + engineTag() + '/';
	}

	static function ensureDir(path:String):Bool
	{
		try
		{
			if (!sys.FileSystem.exists(path))
				sys.FileSystem.createDirectory(path);
			return true;
		}
		catch (e:Dynamic) {}
		return false;
	}

	/**
	 * 由逻辑 key（如 "images/characters/GF_assets.png"）生成安全的文件名。
	 * 用路径分段 + 哈希避免非法字符与冲突。
	 */
	static function cacheFileName(key:String):String
	{
		var safe:String = ~/[^A-Za-z0-9_.-]/g.replace(key, '_');
		// 32 位 FNV-1a 哈希（无依赖），十六进制补零
		var h:Int = 0x811C9DC5; // 2166136261 作为无符号 32 位（Haxe Int 有符号，用十六进制字面量）
		for (i in 0...key.length)
		{
			h ^= key.charCodeAt(i);
			h = h * 16777619;
		}
		var hash:String = StringTools.hex(h & 0xFFFFFFFF, 8);
		if (safe.length > 80) safe = safe.substr(0, 80);
		return safe + '_' + hash + '.pkz';
	}

	public static function cachePathFor(key:String):String
	{
		return getCacheDir() + cacheFileName(key);
	}

	/**
	 * 判断源图是否已有匹配缓存（size + mtime 校验）。
	 * 只查头部，不解压，开销极小。
	 */
	public static function hasValidCache(key:String, sourcePath:String):Bool
	{
		try
		{
			if (!sys.FileSystem.exists(sourcePath)) return false;
			var cachePath:String = cachePathFor(key);
			if (!sys.FileSystem.exists(cachePath)) return false;

			var srcStat = sys.FileSystem.stat(sourcePath);
			if (srcStat == null) return false;

			var fin = sys.io.File.read(cachePath, true);
			var magic:String = fin.readString(4);
			if (magic != 'PKC1') { fin.close(); return false; }
			var ver:Int = fin.readUInt16();
			if (ver != CACHE_VERSION) { fin.close(); return false; }
			fin.readInt32(); // w
			fin.readInt32(); // h
			var srcSz:Float = fin.readDouble();
			var srcMt:Float = fin.readDouble();
			fin.close();

			return srcSz == srcStat.size && srcMt == srcStat.mtime.getTime();
		}
		catch (e:Dynamic) {}
		return false;
	}

	/**
	 * 读取并解压缓存。返回 RGBA 字节 + 尺寸；任何失败返回 null。
	 * srcStat 用于校验，调用方应先确认源图存在。
	 */
	public static function load(key:String, sourcePath:String):Null<CacheImage>
	{
		try
		{
			if (!sys.FileSystem.exists(sourcePath)) return null;
			var srcStat = sys.FileSystem.stat(sourcePath);
			if (srcStat == null) return null;

			var cachePath:String = cachePathFor(key);
			if (!sys.FileSystem.exists(cachePath)) return null;

			var fin = sys.io.File.read(cachePath, true);
			var magic:String = fin.readString(4);
			if (magic != 'PKC1') { fin.close(); return null; }
			var ver:Int = fin.readUInt16();
			if (ver != CACHE_VERSION) { fin.close(); return null; }
			var w:Int = fin.readInt32();
			var h:Int = fin.readInt32();
			var srcSz:Float = fin.readDouble();
			var srcMt:Float = fin.readDouble();
			var rawLen:Float = fin.readDouble();
			if (srcSz != srcStat.size || srcMt != srcStat.mtime.getTime()) { fin.close(); return null; }

			var cmpLenFloat:Float = fin.readDouble();
			var compressedLength:Int = Std.int(cmpLenFloat);
			if (compressedLength <= 0) { fin.close(); return null; }
			var compressed:haxe.io.Bytes = haxe.io.Bytes.alloc(compressedLength);
			fin.readBytes(compressed, 0, compressedLength);
			fin.close();

			var raw:haxe.io.Bytes = haxe.zip.Uncompress.run(compressed);
			if (raw.length != rawLen || raw.length != w * h * 4) return null;

			return {width: w, height: h, data: raw};
		}
		catch (e:Dynamic) {}
		return null;
	}

	/**
	 * 生成缓存：读取 sourcePath 的 RGBA 像素（调用方负责解码），zlib 压缩后写入。
	 * 注意：本函数只负责"存"，解码由工具界面在后台线程完成，避免在缓存模块里
	 * 再引入 native 解码依赖。
	 */
	public static function save(key:String, sourcePath:String, width:Int, height:Int, rgba:haxe.io.Bytes):Bool
	{
		try
		{
			if (rgba == null || width <= 0 || height <= 0) return false;
			if (rgba.length != width * height * 4) return false;
			if (!sys.FileSystem.exists(sourcePath)) return false;

			var dir:String = getCacheDir();
			if (!ensureDir(dir)) return false;

			var srcStat = sys.FileSystem.stat(sourcePath);
			if (srcStat == null) return false;

			var t0:Float = haxe.Timer.stamp();
			var compressed:haxe.io.Bytes = haxe.zip.Compress.run(rgba, 1);
			var compressMs:Int = Math.round((haxe.Timer.stamp() - t0) * 1000);

			var tmpPath:String = cachePathFor(key) + '.tmp';
			var fout = sys.io.File.write(tmpPath, true);
			fout.writeString('PKC1');
			fout.writeUInt16(CACHE_VERSION);
			fout.writeInt32(width);
			fout.writeInt32(height);
			fout.writeDouble(srcStat.size);
			fout.writeDouble(srcStat.mtime.getTime());
			fout.writeDouble(rgba.length);
			fout.writeDouble(compressed.length);
			fout.writeBytes(compressed, 0, compressed.length);
			fout.close();

			// 原子替换，避免写一半被读到
			var finalPath:String = cachePathFor(key);
			try
			{
				if (sys.FileSystem.exists(finalPath)) sys.FileSystem.deleteFile(finalPath);
			}
			catch (e:Dynamic) {}
			sys.FileSystem.rename(tmpPath, finalPath);

			trace('[PredecodeCache] saved $key ${width}x${height} '
				+ Math.round(compressed.length / 1024) + 'KB compress=' + compressMs + 'ms');
			return true;
		}
		catch (e:Dynamic)
		{
			trace('[PredecodeCache] save failed $key: $e');
			return false;
		}
	}

	/** 删除单个缓存 */
	public static function remove(key:String):Bool
	{
		try
		{
			var p:String = cachePathFor(key);
			if (sys.FileSystem.exists(p)) { sys.FileSystem.deleteFile(p); return true; }
		}
		catch (e:Dynamic) {}
		return false;
	}

	/** 清空全部缓存（引擎版本目录） */
	public static function clearAll():Int
	{
		var n:Int = 0;
		try
		{
			var dir:String = getCacheDir();
			if (!sys.FileSystem.exists(dir)) return 0;
			for (name in sys.FileSystem.readDirectory(dir))
			{
				try
				{
					var p:String = dir + name;
					if (sys.FileSystem.exists(p) && !sys.FileSystem.isDirectory(p))
					{
						sys.FileSystem.deleteFile(p);
						n++;
					}
				}
				catch (e:Dynamic) {}
			}
		}
		catch (e:Dynamic) {}
		return n;
	}

	/** 统计缓存数量与总字节 */
	public static function stats():{count:Int, bytes:Int}
	{
		var count:Int = 0;
		var bytes:Int = 0;
		try
		{
			var dir:String = getCacheDir();
			if (!sys.FileSystem.exists(dir)) return {count: 0, bytes: 0};
			for (name in sys.FileSystem.readDirectory(dir))
			{
				try
				{
					var p:String = dir + name;
					if (sys.FileSystem.exists(p) && !sys.FileSystem.isDirectory(p))
					{
						count++;
						bytes += sys.FileSystem.stat(p).size;
					}
				}
				catch (e:Dynamic) {}
			}
		}
		catch (e:Dynamic) {}
		return {count: count, bytes: bytes};
	}
}

typedef CacheImage = {
	var width:Int;
	var height:Int;
	var data:haxe.io.Bytes;
}
#end

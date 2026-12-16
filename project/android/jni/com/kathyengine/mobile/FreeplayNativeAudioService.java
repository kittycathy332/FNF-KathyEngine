package com.kathyengine.mobile;

import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.media.AudioManager;
import android.media.MediaPlayer;
import android.os.IBinder;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileReader;
import java.io.FileWriter;
import java.util.ArrayList;
import java.util.List;

/**
 * Freeplay 试听的 Android 原生音频后端（自治播放引擎）。
 *
 * 试听全程由本服务用 MediaPlayer 驱动；后台完全自治：
 * 媒体卡片按钮经 intent 直接到达本服务，切歌/进度都自己处理，不依赖 Haxe 主循环。
 * 前台保活由 FreeplayMediaService（媒体卡片前台服务）提供，本服务是普通后台 service。
 *
 * 通信：
 * - Haxe→Java 控制文件 ctrl：
 *     play|index|positionMs|rate / pause / resume / seek|ms / rate|val / next / prev / stop
 * - Haxe→Java 列表文件 list：每行 title|mod|instPath|vocalPath
 * - Java→Haxe 状态文件 state：pos|dur|playing|rate|index|err
 * - Java→媒体卡片 文件 mediaState：title|mod|dur|pos|playing|index|total
 *   （与 state 同目录，固定名 freeplay_media_state.txt）
 */
public class FreeplayNativeAudioService extends Service {
	public static final String EXTRA_CTRL_PATH = "kathyengine_na_ctrl";
	public static final String EXTRA_STATE_PATH = "kathyengine_na_state";
	public static final String EXTRA_LIST_PATH = "kathyengine_na_list";

	public static final String ACTION_TOGGLE = "com.kathyengine.mobile.NA_TOGGLE";
	public static final String ACTION_NEXT = "com.kathyengine.mobile.NA_NEXT";
	public static final String ACTION_PREV = "com.kathyengine.mobile.NA_PREV";
	public static final String ACTION_PAUSE = "com.kathyengine.mobile.NA_PAUSE";
	public static final String ACTION_RESUME = "com.kathyengine.mobile.NA_RESUME";
	public static final String ACTION_SEEK = "com.kathyengine.mobile.NA_SEEK";
	public static final String EXTRA_SEEK_POS = "kathyengine_na_seek_pos";

	private static final long TICK_MS = 100L;

	private String ctrlPath;
	private String statePath;
	private String listPath;
	private String mediaStatePath;

	private MediaPlayer inst;
	private MediaPlayer vocal;
	private float rate = 1.0f;
	private String lastCtrlRaw = "";

	private final List<Track> playlist = new ArrayList<Track>();
	private int curIndex = 0;

	private android.os.Handler handler;
	private Runnable tickTask;

	private static class Track {
		String title, mod, inst, vocal;
		Track(String t, String m, String i, String v) { title = t; mod = m; inst = i; vocal = v; }
	}

	@Override public void onCreate() {
		super.onCreate();
		handler = new android.os.Handler(android.os.Looper.getMainLooper());
	}

	@Override
	public int onStartCommand(Intent intent, int flags, int startId) {
		if (intent != null) {
			String c = intent.getStringExtra(EXTRA_CTRL_PATH);
			String s = intent.getStringExtra(EXTRA_STATE_PATH);
			String l = intent.getStringExtra(EXTRA_LIST_PATH);
			if (c != null) ctrlPath = c;
			if (s != null) statePath = s;
			if (l != null) listPath = l;
			if (statePath != null) {
				java.io.File parent = new java.io.File(statePath).getParentFile();
				if (parent != null) mediaStatePath = new java.io.File(parent, "freeplay_media_state.txt").getAbsolutePath();
			}
			String action = intent.getAction();
			if (ACTION_TOGGLE.equals(action)) toggle();
			else if (ACTION_NEXT.equals(action)) skip(1);
			else if (ACTION_PREV.equals(action)) skip(-1);
			else if (ACTION_PAUSE.equals(action)) pause();
			else if (ACTION_RESUME.equals(action)) resume();
			else if (ACTION_SEEK.equals(action)) {
				long pos = intent.getLongExtra(EXTRA_SEEK_POS, 0);
				seekAll(pos);
			}
		}
		loadPlaylist();
		if (tickTask == null) {
			tickTask = new Runnable() {
				@Override public void run() {
					try { pollControl(); } catch (Throwable t) {}
					try { writeState(); } catch (Throwable t) {}
					try { writeMediaState(); } catch (Throwable t) {}
					handler.postDelayed(this, TICK_MS);
				}
			};
			handler.post(tickTask);
		}
		return START_STICKY;
	}

	private void loadPlaylist() {
		if (listPath == null) return;
		playlist.clear();
		try {
			BufferedReader r = new BufferedReader(new FileReader(listPath));
			String line;
			while ((line = r.readLine()) != null) {
				String[] p = line.split("\\|", -1);
				if (p.length >= 4) playlist.add(new Track(p[0], p[1], p[2], p[3]));
			}
			r.close();
		} catch (Throwable t) {}
	}

	/** 轮询控制文件，命令变化时执行 */
	private void pollControl() {
		if (ctrlPath == null) return;
		File f = new File(ctrlPath);
		if (!f.exists()) return;
		String raw = readLine(ctrlPath);
		if (raw == null || raw.length() == 0 || raw.equals(lastCtrlRaw)) return;
		lastCtrlRaw = raw;
		String[] p = raw.split("\\|");
		String cmd = p[0];
		try {
			if ("play".equals(cmd) && p.length >= 4) {
				curIndex = parseInt(p[1]);
				startPlayback(curIndex, parseLong(p[2]), parseFloat(p[3]));
			} else if ("pause".equals(cmd)) pause();
			else if ("resume".equals(cmd)) resume();
			else if ("seek".equals(cmd) && p.length >= 2) seekAll(parseLong(p[1]));
			else if ("rate".equals(cmd) && p.length >= 2) setRateAll(parseFloat(p[1]));
			else if ("next".equals(cmd)) skip(1);
			else if ("prev".equals(cmd)) skip(-1);
			else if ("stop".equals(cmd)) stopAll();
		} catch (Throwable t) {
			writeLine(statePath, "0|0|0|" + rate + "|" + curIndex + "|err:" + t.getMessage());
		}
	}

	private void startPlayback(int index, final long positionMs, float playbackRate) {
		stopAll();
		if (index < 0 || index >= playlist.size()) return;
		curIndex = index;
		rate = playbackRate > 0 ? playbackRate : 1.0f;
		Track t = playlist.get(index);
		try {
			inst = new MediaPlayer();
			inst.setAudioStreamType(AudioManager.STREAM_MUSIC);
			inst.setDataSource(t.inst);
			setRate(inst, rate);
			// 人声字段可能是多个候选路径用 ';' 分隔（Haxe 侧零磁盘 IO），挑第一个存在的
			String vocalPath = pickVocal(t.vocal);
			final boolean hasVocal = vocalPath != null;
			if (hasVocal) {
				vocal = new MediaPlayer();
				vocal.setAudioStreamType(AudioManager.STREAM_MUSIC);
				vocal.setDataSource(vocalPath);
				setRate(vocal, rate);
			}
			// 每轨 prepare 完立即 seek 到同一绝对位置并 start，不互相等待
			MediaPlayer.OnPreparedListener prep = new MediaPlayer.OnPreparedListener() {
				@Override public void onPrepared(MediaPlayer mp) {
					try {
						int dur = mp.getDuration();
						int seekTo = (int) Math.max(0, Math.min(positionMs, dur > 0 ? dur - 1 : positionMs));
						mp.seekTo(seekTo);
					} catch (Throwable th) {}
					try { mp.start(); } catch (Throwable th) {}
				}
			};
			inst.setOnPreparedListener(prep);
			if (hasVocal) vocal.setOnPreparedListener(prep);
			inst.setOnErrorListener(errListener);
			if (hasVocal) vocal.setOnErrorListener(errListener);
			inst.prepareAsync();
			if (hasVocal) vocal.prepareAsync();
		} catch (Throwable th) {
			writeLine(statePath, "0|0|0|" + rate + "|" + curIndex + "|exception:" + th.getMessage());
		}
	}

	private MediaPlayer.OnErrorListener errListener = new MediaPlayer.OnErrorListener() {
		@Override public boolean onError(MediaPlayer mp, int what, int extra) {
			writeLine(statePath, "0|0|0|" + rate + "|" + curIndex + "|media_err:" + what + "/" + extra);
			return true;
		}
	};

	/** 从 ';' 分隔的人声候选路径中挑第一个实际存在的；'-' 或都不存在返回 null */
	private static String pickVocal(String field) {
		if (field == null || field.length() == 0 || "-".equals(field)) return null;
		String[] cands = field.split(";");
		for (String c : cands) {
			if (c != null && c.length() > 0 && new File(c).exists()) return c;
		}
		return null;
	}

	private void skip(int delta) {
		if (playlist.isEmpty()) return;
		int next = (curIndex + delta) % playlist.size();
		if (next < 0) next += playlist.size();
		startPlayback(next, 0, rate);
	}

	private void toggle() {
		boolean playing = false;
		if (inst != null) { try { playing = inst.isPlaying(); } catch (Throwable t) {} }
		if (playing) pause(); else resume();
	}
	private void pause() { applyAll(new PlayerAction() {
		@Override public void run(MediaPlayer mp) { try { if (mp.isPlaying()) mp.pause(); } catch (Throwable t) {} }
	}); }
	private void resume() { applyAll(new PlayerAction() {
		@Override public void run(MediaPlayer mp) { try { if (!mp.isPlaying()) mp.start(); } catch (Throwable t) {} }
	}); }
	private void seekAll(final long ms) { applyAll(new PlayerAction() {
		@Override public void run(MediaPlayer mp) {
			try { long d = mp.getDuration(); mp.seekTo((int) Math.max(0, Math.min(ms, d > 0 ? d - 1 : ms))); }
			catch (Throwable t) {}
		}
	}); }
	private void setRateAll(float r) { rate = r > 0 ? r : 1.0f; applyAll(new PlayerAction() {
		@Override public void run(MediaPlayer mp) { setRate(mp, rate); }
	}); }

	private void setRate(MediaPlayer mp, float r) {
		try {
			if (android.os.Build.VERSION.SDK_INT >= 23) {
				android.media.PlaybackParams pp = mp.getPlaybackParams();
				pp.setSpeed(r); pp.setPitch(r);
				mp.setPlaybackParams(pp);
			}
		} catch (Throwable t) {}
	}

	private interface PlayerAction { void run(MediaPlayer mp); }
	private void applyAll(PlayerAction a) {
		if (inst != null) a.run(inst);
		if (vocal != null) a.run(vocal);
	}
	private void stopAll() {
		if (inst != null) { try { if (inst.isPlaying()) inst.stop(); } catch (Throwable t) {} try { inst.release(); } catch (Throwable t) {} inst = null; }
		if (vocal != null) { try { if (vocal.isPlaying()) vocal.stop(); } catch (Throwable t) {} try { vocal.release(); } catch (Throwable t) {} vocal = null; }
	}

	/** Java→Haxe 状态：pos|dur|playing|rate|index|err */
	private void writeState() {
		long pos = 0, dur = 0;
		boolean playing = false;
		if (inst != null) {
			try { pos = inst.getCurrentPosition(); dur = inst.getDuration(); playing = inst.isPlaying(); }
			catch (Throwable t) {}
		}
		writeLine(statePath, pos + "|" + dur + "|" + (playing ? "1" : "0") + "|" + rate + "|" + curIndex + "|");
	}

	/** 媒体卡片显示状态：title|mod|dur|pos|playing|index|total（Java 直接写，后台也更新） */
	private void writeMediaState() {
		if (mediaStatePath == null) return;
		long pos = 0, dur = 0;
		boolean playing = false;
		if (inst != null) {
			try { pos = inst.getCurrentPosition(); dur = inst.getDuration(); playing = inst.isPlaying(); }
			catch (Throwable t) {}
		}
		String title = "", mod = "";
		if (curIndex >= 0 && curIndex < playlist.size()) {
			Track t = playlist.get(curIndex);
			title = t.title != null ? t.title : "";
			mod = t.mod != null ? t.mod : "";
		}
		writeLine(mediaStatePath, title + "|" + mod + "|" + dur + "|" + pos + "|"
			+ (playing ? "1" : "0") + "|" + curIndex + "|" + playlist.size());
	}

	private static void writeLine(String path, String content) {
		if (path == null) return;
		try { FileWriter fw = new FileWriter(path, false); try { fw.write(content); } finally { fw.close(); } }
		catch (Throwable t) {}
	}
	private static String readLine(String path) {
		try { BufferedReader r = new BufferedReader(new FileReader(path)); try { return r.readLine(); } finally { r.close(); } }
		catch (Throwable t) { return null; }
	}
	private static long parseLong(String s) { try { return Long.parseLong(s.trim()); } catch (Throwable t) { return 0; } }
	private static float parseFloat(String s) { try { return Float.parseFloat(s.trim()); } catch (Throwable t) { return 1.0f; } }
	private static int parseInt(String s) { try { return Integer.parseInt(s.trim()); } catch (Throwable t) { return 0; } }

	@Override public void onDestroy() {
		if (tickTask != null) { handler.removeCallbacks(tickTask); tickTask = null; }
		stopAll();
		super.onDestroy();
	}
	@Override public IBinder onBind(Intent intent) { return null; }
}

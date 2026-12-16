package com.kathyengine.mobile;

import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.media.AudioManager;
import android.media.MediaPlayer;
import android.os.IBinder;

import java.io.File;
import java.io.FileWriter;

/**
 * 【已废弃 - 阶段1验证用】保留仅供参考，现由 FreeplayNativeAudioService 取代。
 * Main 的 DEACTIVATE/ACTIVATE 接力已移除，本服务不再被触发。
 *
 * 【阶段1】Freeplay 切后台时的伴奏(Inst)播放服务。
 *
 * 背景：Lime/SDL 在 Activity onPause 时暂停 OpenAL 音频，Haxe 侧无法在后台出声。
 * 本服务用 Android 原生 MediaPlayer 在后台接续播放同一音频文件，验证
 * "后台能出声 + 进度跟着走"。仅单轨(Inst)，人声与无缝切换留待阶段2。
 *
 * 通信：
 * - Haxe → Java：intent action START(path, positionMs) / STOP；
 * - Java → Haxe/媒体卡片：进度文件 freeplay_bg_progress.txt
 *     = positionMs|durationMs|playing|error
 *
 * 前台服务通知由 FreeplayMediaService 负责（本服务不单独出通知，避免重复）。
 * 但 Android 8+ 后台 MediaPlayer 需要前台服务保活——阶段1 复用媒体卡片服务的
 * 前台状态：本服务随媒体卡片服务一起启动/停止，进程同在前台。
 */
public class FreeplayBgAudioService extends Service {
	public static final String EXTRA_PATH = "kathyengine_bgaudio_path";
	public static final String EXTRA_POSITION = "kathyengine_bgaudio_position";
	public static final String EXTRA_PROGRESS_PATH = "kathyengine_bgaudio_progress";

	public static final String ACTION_START = "com.kathyengine.mobile.BGAUDIO_START";
	public static final String ACTION_STOP = "com.kathyengine.mobile.BGAUDIO_STOP";

	private MediaPlayer player;
	private String progressPath;
	private long basePosition = 0;
	private long startWallClock = 0;
	private android.os.Handler handler;
	private Runnable progressTask;

	@Override
	public void onCreate() {
		super.onCreate();
		handler = new android.os.Handler(android.os.Looper.getMainLooper());
	}

	@Override
	public int onStartCommand(Intent intent, int flags, int startId) {
		if (intent == null) return START_NOT_STICKY;
		String action = intent.getAction();
		if (ACTION_STOP.equals(action)) { stopPlayback(); stopSelf(); return START_NOT_STICKY; }
		if (!ACTION_START.equals(action)) return START_NOT_STICKY;

		String path = intent.getStringExtra(EXTRA_PATH);
		String pp = intent.getStringExtra(EXTRA_PROGRESS_PATH);
		if (pp != null) progressPath = pp;
		basePosition = intent.getLongExtra(EXTRA_POSITION, 0);
		if (path == null || !new File(path).exists()) {
			writeProgress(0, 0, false, "missing:" + path);
			return START_NOT_STICKY;
		}

		startPlayback(path, basePosition);
		return START_NOT_STICKY;
	}

	private void startPlayback(String path, final long positionMs) {
		stopPlayback();
		try {
			player = new MediaPlayer();
			player.setAudioStreamType(AudioManager.STREAM_MUSIC);
			player.setDataSource(path);
			player.setOnPreparedListener(new MediaPlayer.OnPreparedListener() {
				@Override public void onPrepared(MediaPlayer mp) {
					try {
						int pos = (int) Math.max(0, Math.min(positionMs, mp.getDuration() - 1));
						mp.seekTo(pos);
					} catch (Throwable t) {}
					try { mp.start(); } catch (Throwable t) {}
					startWallClock = System.currentTimeMillis();
					startProgressPolling();
				}
			});
			player.setOnErrorListener(new MediaPlayer.OnErrorListener() {
				@Override public boolean onError(MediaPlayer mp, int what, int extra) {
					writeProgress(0, 0, false, "media_error:" + what + "/" + extra);
					return true;
				}
			});
			player.prepareAsync();
		} catch (Throwable t) {
			writeProgress(0, 0, false, "exception:" + t.getMessage());
		}
	}

	private void startProgressPolling() {
		if (progressTask != null) handler.removeCallbacks(progressTask);
		progressTask = new Runnable() {
			@Override public void run() {
				long pos = 0, dur = 0;
				boolean playing = false;
				if (player != null) {
					try { pos = player.getCurrentPosition(); dur = player.getDuration(); playing = player.isPlaying(); }
					catch (Throwable t) {}
				}
				writeProgress(pos, dur, playing, "");
				if (player != null) handler.postDelayed(this, 250L);
			}
		};
		handler.post(progressTask);
	}

	private void writeProgress(long pos, long dur, boolean playing, String err) {
		if (progressPath == null) return;
		try {
			FileWriter fw = new FileWriter(progressPath, false);
			try { fw.write(pos + "|" + dur + "|" + (playing ? "1" : "0") + "|" + err); }
			finally { fw.close(); }
		} catch (Throwable t) {}
	}

	private void stopPlayback() {
		if (progressTask != null) { handler.removeCallbacks(progressTask); progressTask = null; }
		if (player != null) {
			try { if (player.isPlaying()) player.stop(); } catch (Throwable t) {}
			try { player.release(); } catch (Throwable t) {}
			player = null;
			// 通知媒体卡片服务：后台播放已停，回到 Haxe 的进度
			try { writeProgress(0, 0, false, ""); } catch (Throwable t) {}
		}
	}

	@Override public void onDestroy() { stopPlayback(); super.onDestroy(); }
	@Override public IBinder onBind(Intent intent) { return null; }
}

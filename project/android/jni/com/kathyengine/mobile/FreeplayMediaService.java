package com.kathyengine.mobile;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Paint;
import android.graphics.drawable.Drawable;
import android.media.MediaMetadata;
import android.media.session.MediaSession;
import android.media.session.PlaybackState;
import android.os.Build;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;

import java.io.BufferedReader;
import java.io.FileReader;
import java.io.FileWriter;

/**
 * Freeplay 试听的媒体卡片前台服务。
 *
 * 音频播放仍由 Haxe 侧（FlxG.sound.music + 人声双轨 + 流式解码）负责——
 * 保留试听的全部特性；本服务只负责「原生媒体卡片」这一层：
 * - MediaSession + MediaStyle 通知：曲名/模组名/进度时间 + 播放暂停/上一曲/下一曲；
 * - 与 Haxe 用两个文件通信（和预解码同一套成熟机制，跨线程安全）：
 *     状态文件 Haxe→Java：title|mod|durationMs|positionMs|playing|songIndex|totalSongs
 *     控制文件 Java→Haxe：next / prev / toggle / none（按钮点击写入）
 * - 通知按钮/系统媒体按钮写控制文件；Haxe 在 update() 消费并切歌，同步游戏内选中项。
 *
 * 不使用 MediaPlayer：音频源在 Haxe 侧，Java 只做展示与控制转发。
 */
public class FreeplayMediaService extends Service {
	public static final String EXTRA_STATE_PATH = "kathyengine_fmedia_state";
	public static final String EXTRA_CONTROL_PATH = "kathyengine_fmedia_control";

	private static final String ACTION_TOGGLE = "com.kathyengine.mobile.FMEDIA_TOGGLE";
	private static final String ACTION_NEXT = "com.kathyengine.mobile.FMEDIA_NEXT";
	private static final String ACTION_PREV = "com.kathyengine.mobile.FMEDIA_PREV";
	private static final String ACTION_STOP = "com.kathyengine.mobile.FMEDIA_STOP";

	private static final String CHANNEL_ID = "kathyengine_freeplay_media";
	private static final int NOTIFICATION_ID = 0x4B544D45; // "KTME"

	private static final long POLL_MS = 300L;

	private Handler handler;
	private Runnable pollTask;
	private MediaSession mediaSession;
	private String statePath;
	private String controlPath;
	private boolean running = false;

	// 最近一次状态（供通知/MediaSession 展示）
	private String curTitle = "";
	private String curMod = "";
	private long curDuration = 0;
	private long curPosition = 0;
	private boolean curPlaying = false;
	private int curIndex = 0;
	private int curTotal = 0;

	@Override
	public void onCreate() {
		super.onCreate();
		handler = new Handler(Looper.getMainLooper());
		setupMediaSession();
	}

	@Override
	public int onStartCommand(Intent intent, int flags, int startId) {
		if (intent != null) {
			String s = intent.getStringExtra(EXTRA_STATE_PATH);
			if (s != null) statePath = s;
			String c = intent.getStringExtra(EXTRA_CONTROL_PATH);
			if (c != null) controlPath = c;

			String action = intent.getAction();
			if (action != null) {
				// 原生后端激活时，把按钮直接转发给原生引擎（后台也能响应，不依赖 Haxe）
				if (isNativeActive()) {
					if (ACTION_TOGGLE.equals(action)) forwardToNative(FreeplayNativeAudioService.ACTION_TOGGLE);
					else if (ACTION_NEXT.equals(action)) forwardToNative(FreeplayNativeAudioService.ACTION_NEXT);
					else if (ACTION_PREV.equals(action)) forwardToNative(FreeplayNativeAudioService.ACTION_PREV);
					else if (ACTION_STOP.equals(action)) { stopSelfSafely(); return START_NOT_STICKY; }
				} else {
					if (ACTION_TOGGLE.equals(action)) writeControl("toggle");
					else if (ACTION_NEXT.equals(action)) writeControl("next");
					else if (ACTION_PREV.equals(action)) writeControl("prev");
					else if (ACTION_STOP.equals(action)) { stopSelfSafely(); return START_NOT_STICKY; }
				}
			}
		}
		ensureChannel();
		publishInitial();

		if (!running) {
			running = true;
			pollTask = new Runnable() {
				@Override public void run() {
					try { tick(); } catch (Throwable t) {}
					if (running) handler.postDelayed(this, POLL_MS);
				}
			};
			handler.post(pollTask);
		}
		return START_NOT_STICKY;
	}

	private void setupMediaSession() {
		try {
			mediaSession = new MediaSession(this, "KathyEngineFreeplay");
			mediaSession.setCallback(new MediaSession.Callback() {
				@Override public void onPlay() {
					if (isNativeActive()) forwardToNative(FreeplayNativeAudioService.ACTION_RESUME);
					else writeControl("play");
				}
				@Override public void onPause() {
					if (isNativeActive()) forwardToNative(FreeplayNativeAudioService.ACTION_PAUSE);
					else writeControl("pause");
				}
				@Override public void onSkipToNext() {
					if (isNativeActive()) forwardToNative(FreeplayNativeAudioService.ACTION_NEXT);
					else writeControl("next");
				}
				@Override public void onSkipToPrevious() {
					if (isNativeActive()) forwardToNative(FreeplayNativeAudioService.ACTION_PREV);
					else writeControl("prev");
				}
				@Override public void onSeekTo(long pos) {
					// 通知栏/耳机/车机的拖动进度请求
					if (isNativeActive()) forwardSeekToNative(pos);
					else writeControl("seek|" + pos);
				}
				@Override public void onStop() { stopSelfSafely(); }
			});
			mediaSession.setFlags(MediaSession.FLAG_HANDLES_MEDIA_BUTTONS
				| MediaSession.FLAG_HANDLES_TRANSPORT_CONTROLS);
			mediaSession.setActive(true);
		} catch (Throwable t) {
			mediaSession = null;
		}
	}

	/** 轮询状态文件并更新通知 + MediaSession 元数据 */
	private void tick() {
		String line;
		if (isNativeActive()) {
			// 原生后端激活：直接读原生引擎写的 media_state（Java→Java，后台也实时更新）
			line = readNativeMediaState();
		} else {
			line = readState();
		}
		if (line == null) return;
		String[] p = line.split("\\|");
		if (p.length < 6) return;
		curTitle = p[0];
		curMod = p[1];
		curDuration = parseLong(p[2]);
		curPosition = parseLong(p[3]);
		curPlaying = "1".equals(p[4]);
		curIndex = parseInt(p[5]);
		curTotal = p.length >= 7 ? parseInt(p[6]) : 0;

		updateMediaSession();
		publish(false);
	}

	/** 读后台播放进度文件：positionMs|durationMs|playing|error（与 state/control 文件同目录） */
	/** 读原生引擎写的媒体卡片状态（与 state 同目录） */
	private String readNativeMediaState() {
		try {
			if (statePath == null) return null;
			java.io.File parent = new java.io.File(statePath).getParentFile();
			if (parent == null) return null;
			java.io.File f = new java.io.File(parent, "freeplay_media_state.txt");
			if (!f.exists()) return null;
			BufferedReader r = new BufferedReader(new FileReader(f));
			try { return r.readLine(); } finally { r.close(); }
		} catch (Throwable t) { return null; }
	}

	private void updateMediaSession() {
		if (mediaSession == null) return;
		try {
			MediaMetadata.Builder meta = new MediaMetadata.Builder()
				.putString(MediaMetadata.METADATA_KEY_TITLE, curTitle)
				.putString(MediaMetadata.METADATA_KEY_ARTIST, curMod)
				.putLong(MediaMetadata.METADATA_KEY_DURATION, curDuration);
			mediaSession.setMetadata(meta.build());

			int state = curPlaying ? PlaybackState.STATE_PLAYING : PlaybackState.STATE_PAUSED;
			long actions = PlaybackState.ACTION_PLAY | PlaybackState.ACTION_PAUSE
				| PlaybackState.ACTION_PLAY_PAUSE
				| PlaybackState.ACTION_SKIP_TO_NEXT | PlaybackState.ACTION_SKIP_TO_PREVIOUS
				| PlaybackState.ACTION_SEEK_TO;
			PlaybackState.Builder ps = new PlaybackState.Builder()
				.setState(state, curPosition, 1.0f, android.os.SystemClock.elapsedRealtime())
				.setActions(actions);
			mediaSession.setPlaybackState(ps.build());
		} catch (Throwable t) {}
	}

	private void publishInitial() {
		Notification n = buildNotification();
		try {
			if (Build.VERSION.SDK_INT >= 34)
				startForeground(NOTIFICATION_ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK);
			else
				startForeground(NOTIFICATION_ID, n);
		} catch (Throwable t) {
			try { startForeground(NOTIFICATION_ID, n); } catch (Throwable ignored) {}
		}
	}

	private void publish(boolean unused) {
		try {
			NotificationManager nm =
				(NotificationManager) getSystemService(Context.NOTIFICATION_SERVICE);
			if (nm != null) nm.notify(NOTIFICATION_ID, buildNotification());
		} catch (Throwable t) {}
	}

	private Notification buildNotification() {
		ensureChannel();

		Intent launch = getPackageManager().getLaunchIntentForPackage(getPackageName());
		PendingIntent contentPi = null;
		if (launch != null) {
			int flags = PendingIntent.FLAG_UPDATE_CURRENT;
			if (Build.VERSION.SDK_INT >= 31) flags |= PendingIntent.FLAG_IMMUTABLE;
			launch.addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP);
			contentPi = PendingIntent.getActivity(this, 0, launch, flags);
		}

		Notification.Builder b;
		if (Build.VERSION.SDK_INT >= 26)
			b = new Notification.Builder(this, CHANNEL_ID);
		else
			b = new Notification.Builder(this);

		String sub = curMod;
		if (curTotal > 0) sub = sub + "  (" + (curIndex + 1) + "/" + curTotal + ")";
		String time = formatTime(curPosition) + " / " + formatTime(curDuration);

		try {
			// MediaStyle：让系统识别为媒体通知（耳机/蓝牙按键可控制），并显示紧凑的媒体卡片
			Notification.MediaStyle style = new Notification.MediaStyle();
			if (mediaSession != null) style.setMediaSession(mediaSession.getSessionToken());
			style.setShowActionsInCompactView(0, 1, 2); // 折叠态也显示 上一曲/播放/下一曲
			b.setStyle(style);
		} catch (Throwable ignored) {}

		b.setSmallIcon(com.kathyengine.data.R.drawable.ic_media_play)
			.setContentTitle(curTitle.length() > 0 ? curTitle
				: getString(com.kathyengine.data.R.string.fmedia_nowplaying))
			.setContentText(sub)
			.setSubText(time)
			.setOngoing(curPlaying)
			.setAutoCancel(false)
			.setOnlyAlertOnce(true)
			.setCategory(Notification.CATEGORY_TRANSPORT)
			.setProgress(100, (int) (curDuration > 0 ? curPosition * 100 / curDuration : 0), false);
		if (Build.VERSION.SDK_INT >= 21) b.setColor(getAccentColor());
		if (Build.VERSION.SDK_INT < 26) b.setPriority(Notification.PRIORITY_LOW);
		if (contentPi != null) b.setContentIntent(contentPi);

		// 三个控制按钮
		b.addAction(new Notification.Action.Builder(null,
			getString(com.kathyengine.data.R.string.fmedia_prev), actionIntent(ACTION_PREV, 1)).build())
		 .addAction(new Notification.Action.Builder(null,
			getString(curPlaying ? com.kathyengine.data.R.string.fmedia_pause
				: com.kathyengine.data.R.string.fmedia_play), actionIntent(ACTION_TOGGLE, 2)).build())
		 .addAction(new Notification.Action.Builder(null,
			getString(com.kathyengine.data.R.string.fmedia_next), actionIntent(ACTION_NEXT, 3)).build());

		return b.build();
	}

	private PendingIntent actionIntent(String action, int reqCode) {
		Intent i = new Intent(this, FreeplayMediaService.class);
		i.setAction(action);
		int flags = PendingIntent.FLAG_UPDATE_CURRENT;
		if (Build.VERSION.SDK_INT >= 31) flags |= PendingIntent.FLAG_IMMUTABLE;
		return PendingIntent.getService(this, reqCode, i, flags);
	}

	/** 原生后端是否激活（标志文件在 state 同目录） */
	private boolean isNativeActive() {
		if (statePath == null) return false;
		try {
			java.io.File parent = new java.io.File(statePath).getParentFile();
			if (parent == null) return false;
			java.io.File f = new java.io.File(parent, "freeplay_native_active.txt");
			if (!f.exists()) return false;
			BufferedReader r = new BufferedReader(new FileReader(f));
			try { return "1".equals(String.valueOf(r.readLine()).trim()); } finally { r.close(); }
		} catch (Throwable t) { return false; }
	}

	/** 把媒体卡片按钮直接转发给原生引擎 */
	private void forwardToNative(String action) {
		try {
			Intent i = new Intent(this, FreeplayNativeAudioService.class);
			i.setAction(action);
			startService(i);
		} catch (Throwable t) {}
	}

	/** 把 seek 请求转发给原生引擎 */
	private void forwardSeekToNative(long posMs) {
		try {
			Intent i = new Intent(this, FreeplayNativeAudioService.class);
			i.setAction(FreeplayNativeAudioService.ACTION_SEEK);
			i.putExtra(FreeplayNativeAudioService.EXTRA_SEEK_POS, posMs);
			startService(i);
		} catch (Throwable t) {}
	}

	private void writeControl(String cmd) {
		if (controlPath == null) return;
		try {
			FileWriter fw = new FileWriter(controlPath, false);
			try { fw.write(cmd); } finally { fw.close(); }
		} catch (Throwable t) {}
	}

	private String readState() {
		if (statePath == null) return null;
		BufferedReader r = null;
		try {
			r = new BufferedReader(new FileReader(statePath));
			return r.readLine();
		} catch (Throwable t) {
			return null;
		} finally {
			if (r != null) { try { r.close(); } catch (Throwable ignored) {} }
		}
	}

	private void ensureChannel() {
		if (Build.VERSION.SDK_INT < 26) return;
		try {
			NotificationManager nm =
				(NotificationManager) getSystemService(Context.NOTIFICATION_SERVICE);
			if (nm == null || nm.getNotificationChannel(CHANNEL_ID) != null) return;
			NotificationChannel ch = new NotificationChannel(CHANNEL_ID, "Freeplay playback",
				NotificationManager.IMPORTANCE_LOW);
			ch.setDescription("Now playing in Freeplay");
			ch.setSound(null, null);
			ch.enableVibration(false);
			nm.createNotificationChannel(ch);
		} catch (Throwable t) {}
	}

	private int getAccentColor() {
		if (Build.VERSION.SDK_INT >= 31) {
			try { return getResources().getColor(android.R.color.system_accent1_600, null); }
			catch (Throwable t) {}
		}
		return 0xFF2E8B8B;
	}

	private static String formatTime(long ms) {
		long totalSec = Math.max(0, ms) / 1000;
		long m = totalSec / 60;
		long s = totalSec % 60;
		return (m < 10 ? "0" : "") + m + ":" + (s < 10 ? "0" : "") + s;
	}

	private static long parseLong(String s) {
		try { return Long.parseLong(s.trim()); } catch (Throwable t) { return 0; }
	}

	private static int parseInt(String s) {
		try { return Integer.parseInt(s.trim()); } catch (Throwable t) { return 0; }
	}

	private void stopSelfSafely() {
		running = false;
		if (handler != null && pollTask != null) handler.removeCallbacks(pollTask);
		try { stopForeground(true); } catch (Throwable t) {}
		if (mediaSession != null) {
			try { mediaSession.setActive(false); mediaSession.release(); } catch (Throwable t) {}
			mediaSession = null;
		}
		stopSelf();
	}

	@Override public void onDestroy() { stopSelfSafely(); super.onDestroy(); }
	@Override public IBinder onBind(Intent intent) { return null; }
}

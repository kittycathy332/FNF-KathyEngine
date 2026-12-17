package com.kathyengine.mobile;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.content.res.Configuration;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.media.MediaMetadata;
import android.media.session.MediaSession;
import android.media.session.PlaybackState;
import android.os.Build;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;

/**
 * Freeplay 试听的媒体卡片前台服务。
 *
 * 与游戏同进程，所有状态/控制/封面都走进程内 FreeplayBridge 内存桥——
 * 不落盘、不轮询文件。Haxe 推状态到桥，本服务读桥刷通知；按钮写桥命令队列，
 * Haxe 在 update() 里拉取。原生后端激活时按钮直接转发给原生引擎（后台也能响应）。
 */
public class FreeplayMediaService extends Service {
	private static final String ACTION_TOGGLE = "com.kathyengine.mobile.FMEDIA_TOGGLE";
	private static final String ACTION_NEXT = "com.kathyengine.mobile.FMEDIA_NEXT";
	private static final String ACTION_PREV = "com.kathyengine.mobile.FMEDIA_PREV";
	private static final String ACTION_STOP = "com.kathyengine.mobile.FMEDIA_STOP";
	private static final String ACTION_MODE = "com.kathyengine.mobile.FMEDIA_MODE";

	private static final String CHANNEL_ID = "kathyengine_freeplay_media";
	private static final int NOTIFICATION_ID = 0x4B544D45; // "KTME"
	private static final long POLL_MS = 300L;

	private Handler handler;
	private Runnable pollTask;
	private MediaSession mediaSession;
	private boolean running = false;

	// 最近一次状态快照（供通知/MediaSession 展示）
	private String curTitle = "";
	private String curMod = "";
	private long curDuration = 0;
	private long curPosition = 0;
	private boolean curPlaying = false;
	private int curIndex = 0;
	private int curTotal = 0;

	// 封面图标缓存：路径 / 播放态 / uiMode 任一变化才重建（含右下角状态徽章），避免每 300ms 重复解码
	private String lastIconAbs = "";
	private boolean lastIconPlaying = false;
	private Bitmap lastIconBmp = null;

	@Override
	public void onCreate() {
		super.onCreate();
		handler = new Handler(Looper.getMainLooper());
		setupMediaSession();
	}

	@Override
	public int onStartCommand(Intent intent, int flags, int startId) {
		if (intent != null) {
			String action = intent.getAction();
			if (action != null) {
				// 模式切换与后端无关，统一处理：循环 单曲→列表→顺序
				if (ACTION_MODE.equals(action)) {
					FreeplayBridge.cyclePlayMode();
					publish(false); // 立即刷新通知上的模式文字
				}
				else if (FreeplayBridge.isNativeActive()) {
					if (ACTION_TOGGLE.equals(action)) forwardToNative(FreeplayNativeAudioService.ACTION_TOGGLE);
					else if (ACTION_NEXT.equals(action)) forwardToNative(FreeplayNativeAudioService.ACTION_NEXT);
					else if (ACTION_PREV.equals(action)) forwardToNative(FreeplayNativeAudioService.ACTION_PREV);
					else if (ACTION_STOP.equals(action)) { stopSelfSafely(); return START_NOT_STICKY; }
				} else {
					if (ACTION_TOGGLE.equals(action)) FreeplayBridge.postMediaCommand("toggle");
					else if (ACTION_NEXT.equals(action)) FreeplayBridge.postMediaCommand("next");
					else if (ACTION_PREV.equals(action)) FreeplayBridge.postMediaCommand("prev");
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
					if (FreeplayBridge.isNativeActive()) forwardToNative(FreeplayNativeAudioService.ACTION_RESUME);
					else FreeplayBridge.postMediaCommand("play");
				}
				@Override public void onPause() {
					if (FreeplayBridge.isNativeActive()) forwardToNative(FreeplayNativeAudioService.ACTION_PAUSE);
					else FreeplayBridge.postMediaCommand("pause");
				}
				@Override public void onSkipToNext() {
					if (FreeplayBridge.isNativeActive()) forwardToNative(FreeplayNativeAudioService.ACTION_NEXT);
					else FreeplayBridge.postMediaCommand("next");
				}
				@Override public void onSkipToPrevious() {
					if (FreeplayBridge.isNativeActive()) forwardToNative(FreeplayNativeAudioService.ACTION_PREV);
					else FreeplayBridge.postMediaCommand("prev");
				}
				@Override public void onSeekTo(long pos) {
					if (FreeplayBridge.isNativeActive()) forwardSeekToNative(pos);
					else FreeplayBridge.postMediaCommand("seek|" + pos);
				}
			@Override public void onStop() { stopSelfSafely(); }
			@Override public void onCustomAction(String action, android.os.Bundle extras) {
				// ROM 媒体卡片（如 ColorOS/RealmeUI）可能读取 MediaSession 的 custom actions
				// 来渲染控制按钮；这里复用与通知按钮完全一致的语义。
				if ("mode".equals(action)) {
					FreeplayBridge.cyclePlayMode();
					// 立即刷新 MediaSession 的 custom action 图标（模式不同图标不同），
					// 否则要等下一个 300ms tick，用户点了看不出变化。
					updateMediaSession();
					publish(false);
				} else if ("close".equals(action)) {
					stopSelfSafely();
				} else if ("next".equals(action)) {
					if (FreeplayBridge.isNativeActive()) forwardToNative(FreeplayNativeAudioService.ACTION_NEXT);
					else FreeplayBridge.postMediaCommand("next");
				} else if ("prev".equals(action)) {
					if (FreeplayBridge.isNativeActive()) forwardToNative(FreeplayNativeAudioService.ACTION_PREV);
					else FreeplayBridge.postMediaCommand("prev");
				} else if ("toggle".equals(action)) {
					if (FreeplayBridge.isNativeActive()) forwardToNative(FreeplayNativeAudioService.ACTION_TOGGLE);
					else FreeplayBridge.postMediaCommand("toggle");
				}
			}
		});
			mediaSession.setFlags(MediaSession.FLAG_HANDLES_MEDIA_BUTTONS
				| MediaSession.FLAG_HANDLES_TRANSPORT_CONTROLS);
			mediaSession.setActive(true);
		} catch (Throwable t) {
			mediaSession = null;
		}
	}

	/** 从内存桥读卡片状态快照，更新通知 + MediaSession 元数据 */
	private void tick() {
		if (!FreeplayBridge.isMediaActive() && !FreeplayBridge.isNativeActive()) return;
		String[] p = FreeplayBridge.getCardSnapshot();
		if (p == null || p.length < 7) return;
		curTitle = p[0];
		curMod = p[1];
		curDuration = parseLong(p[2]);
		curPosition = parseLong(p[3]);
		curPlaying = "1".equals(p[4]);
		curIndex = parseInt(p[5]);
		curTotal = parseInt(p[6]);

		updateMediaSession();
		publish(false);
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
			// 只注册标准 actions 位掩码【没有】的两个自定义操作：模式 / 关闭。
			// prev/play/next 已由上面的 setActions(位掩码) 提供，若这里再注册一遍，
			// 部分 ROM（如 ColorOS）会把位掩码按钮 + custom 按钮叠加渲染 → prev/play 重复。
			// 三种模式用三张不同图标，切换后图标本身变化，一眼能看出生效。
			// label 用当前模式文字：部分 ROM 会把它显示/读屏出来，帮助识别用途。
			int modeLabel, modeIcon;
			switch (FreeplayBridge.getPlayMode()) {
				case FreeplayBridge.MODE_SINGLE:
					modeLabel = com.kathyengine.data.R.string.fmedia_mode_single;
					modeIcon = com.kathyengine.data.R.drawable.ic_mode_single; break;
				case FreeplayBridge.MODE_SEQUENCE:
					modeLabel = com.kathyengine.data.R.string.fmedia_mode_sequence;
					modeIcon = com.kathyengine.data.R.drawable.ic_mode_sequence; break;
				default:
					modeLabel = com.kathyengine.data.R.string.fmedia_mode_loop;
					modeIcon = com.kathyengine.data.R.drawable.ic_mode_loop; break;
			}
			ps.addCustomAction(new PlaybackState.CustomAction.Builder("mode", getString(modeLabel),
				modeIcon).build());
			ps.addCustomAction(new PlaybackState.CustomAction.Builder("close", "close",
				android.R.drawable.ic_menu_close_clear_cancel).build());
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
			Notification.MediaStyle style = new Notification.MediaStyle();
			if (mediaSession != null) style.setMediaSession(mediaSession.getSessionToken());
			style.setShowActionsInCompactView(0, 1, 2);
			b.setStyle(style);
		} catch (Throwable ignored) {}

		Bitmap icon = getIconBitmap(curPlaying);
		if (icon != null) b.setLargeIcon(icon);

		// smallIcon（系统画在 largeIcon 右下角的角标）随播放态切换：
		// 播放跟随系统（浅→light张嘴，深→dark闭嘴），暂停反转。
		// 这样通知里只有一个软件 logo，同时表达状态与深浅色，不再另画徽章。
		boolean night = isNightMode();
		int smallIcon;
		if (curPlaying) smallIcon = night ? com.kathyengine.data.R.drawable.ic_logo_dark
										  : com.kathyengine.data.R.drawable.ic_logo_light;
		else smallIcon = night ? com.kathyengine.data.R.drawable.ic_logo_light
							   : com.kathyengine.data.R.drawable.ic_logo_dark;
		b.setSmallIcon(smallIcon)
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

		b.addAction(new Notification.Action.Builder(null,
			getString(com.kathyengine.data.R.string.fmedia_prev), actionIntent(ACTION_PREV, 1)).build())
		 .addAction(new Notification.Action.Builder(null,
			getString(curPlaying ? com.kathyengine.data.R.string.fmedia_pause
				: com.kathyengine.data.R.string.fmedia_play), actionIntent(ACTION_TOGGLE, 2)).build())
		 .addAction(new Notification.Action.Builder(null,
			getString(com.kathyengine.data.R.string.fmedia_next), actionIntent(ACTION_NEXT, 3)).build());

		// 展开态额外按钮：模式切换 + X 关闭（compact 视图仍只显示前 3 个播放控制）
		int modeLabel;
		switch (FreeplayBridge.getPlayMode()) {
			case FreeplayBridge.MODE_SINGLE: modeLabel = com.kathyengine.data.R.string.fmedia_mode_single; break;
			case FreeplayBridge.MODE_SEQUENCE: modeLabel = com.kathyengine.data.R.string.fmedia_mode_sequence; break;
			default: modeLabel = com.kathyengine.data.R.string.fmedia_mode_loop; break;
		}
		b.addAction(new Notification.Action.Builder(null,
			getString(modeLabel), actionIntent(ACTION_MODE, 4)).build())
		 .addAction(new Notification.Action.Builder(null,
			getString(com.kathyengine.data.R.string.fmedia_close), actionIntent(ACTION_STOP, 5)).build());

		return b.build();
	}

	private PendingIntent actionIntent(String action, int reqCode) {
		Intent i = new Intent(this, FreeplayMediaService.class);
		i.setAction(action);
		int flags = PendingIntent.FLAG_UPDATE_CURRENT;
		if (Build.VERSION.SDK_INT >= 31) flags |= PendingIntent.FLAG_IMMUTABLE;
		return PendingIntent.getService(this, reqCode, i, flags);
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

	/**
	 * 取通知封面图标：播放时取 lose 帧（第1帧），暂停时取 default 帧（第0帧）。
	 * 图标路径来自内存桥（Haxe 推来的源文件路径，不落盘）；Java 同进程直接解码。
	 * 右下角叠加状态徽章：播放跟随系统 uiMode（浅=张嘴/深=闭嘴），暂停反转。
	 */
	private Bitmap getIconBitmap(boolean playing) {
		String raw = FreeplayBridge.getCardIconPath();
		if (raw == null || raw.length() == 0) {
			recycleIconCache();
			return null;
		}
		// 支持候选路径串（';' 分隔）：挑第一个存在的。普通模式推单路径，原生模式推候选串。
		String abs = raw;
		if (raw.indexOf(';') >= 0) {
			abs = null;
			String[] cands = raw.split(";");
			for (String c : cands) {
				if (c != null && c.length() > 0 && new java.io.File(c).exists()) { abs = c; break; }
			}
			if (abs == null) { recycleIconCache(); return null; }
		} else if (!new java.io.File(abs).exists()) {
			recycleIconCache();
			return null;
		}
		// 缓存 key：路径 + 播放态。封面只随播放帧（lose/default）变，不含徽章。
		if (lastIconBmp != null && abs.equals(lastIconAbs) && playing == lastIconPlaying)
			return lastIconBmp;

		Bitmap src = null;
		try {
			src = BitmapFactory.decodeFile(abs);
			if (src == null || src.getWidth() <= 0 || src.getHeight() <= 0) {
				recycleIconCache(); return null;
			}
			int frames = Math.max(1, Math.round((float) src.getWidth() / (float) src.getHeight()));
			int frameW = src.getWidth() / frames;
			int idx = playing ? 1 : 0;
			if (idx >= frames) idx = 0; // 单帧图标兜底
			int x = idx * frameW;
			if (x + frameW > src.getWidth()) x = 0;
			Bitmap cropped = Bitmap.createBitmap(src, x, 0, frameW, src.getHeight());

			recycleIconCache();
			lastIconBmp = cropped;
			lastIconAbs = abs;
			lastIconPlaying = playing;
			return lastIconBmp;
		} catch (Throwable t) {
			recycleIconCache();
			return null;
		} finally {
			if (src != null && lastIconBmp != src) { try { src.recycle(); } catch (Throwable t) {} }
		}
	}

	/** 当前是否深色模式 */
	private boolean isNightMode() {
		try {
			int ui = getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK;
			return ui == Configuration.UI_MODE_NIGHT_YES;
		} catch (Throwable t) { return false; }
	}

	private void recycleIconCache() {
		if (lastIconBmp != null) { try { lastIconBmp.recycle(); } catch (Throwable t) {} lastIconBmp = null; }
		lastIconAbs = "";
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
		// 两种模式都要置 stop 标志，让游戏内同步退出试听态（否则卡在暂停、需手动按 B）。
		// 用独立标志位而非命令队列：原生模式下 updateMediaCard 会提前 return，消费不到普通命令。
		FreeplayBridge.requestStop();
		if (FreeplayBridge.isNativeActive())
			forwardToNative(FreeplayNativeAudioService.ACTION_STOP);
		else
			FreeplayBridge.postMediaCommand("stop"); // 普通 Haxe 试听：兼容既有命令消费路径
		running = false;
		recycleIconCache();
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

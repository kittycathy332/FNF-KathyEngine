package com.kathyengine.mobile;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.os.Build;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.PowerManager;

import java.io.BufferedReader;
import java.io.FileReader;

/**
 * 图集预解码的前台保活服务。
 *
 * 为什么需要它：
 * - Haxe 解码线程是独立 pthread，Activity onPause 不会直接杀掉它；
 *   但 Android 12+ 会把后台进程降优先级甚至冻结，仅靠"忽略电池优化"不可靠。
 * - 前台服务（Foreground Service）是 Android 官方唯一能保证后台长期执行任务的机制，
 *   它运行的进程优先级高，系统不会冻结，并且必须带一条常驻通知。
 *
 * 与 Haxe 解码线程的通信用"进度文件"契约（纯文件系统，跨线程安全）：
 * - Haxe 线程每完成一张图写一行 progressPath：
 *     done|total|percent|finished|lastKey
 * - 本服务定时轮询该文件，更新前台通知；读到 finished=1 后保持 4 秒再收尾。
 *
 * 通知更新完全在本服务的 Java 线程里完成，不依赖 Flixel 的 update()，
 * 因此切后台、渲染循环停止后进度依然会更新。
 */
public class PredecodeService extends Service {
	public static final String EXTRA_PROGRESS_PATH = "kathyengine_progress_path";
	public static final String EXTRA_TITLE = "kathyengine_progress_title";

	private static final String CHANNEL_ID = "kathyengine_progress";
	private static final int NOTIFICATION_ID = 0x4B544845;
	private static final long POLL_MS = 300L;
	private static final long FINISH_HOLD_MS = 4000L;

	private Handler handler;
	private Runnable pollTask;
	private PowerManager.WakeLock wakeLock;
	private String progressPath;
	private String title;
	private boolean running = false;
	private long finishAt = -1;

	@Override
	public void onCreate() {
		super.onCreate();
		handler = new Handler(Looper.getMainLooper());
		try {
			PowerManager pm = (PowerManager) getSystemService(Context.POWER_SERVICE);
			if (pm != null) {
				wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "KathyEngine:Predecode");
				wakeLock.setReferenceCounted(false);
				wakeLock.acquire();
			}
		} catch (Throwable t) {
			wakeLock = null;
		}
	}

	@Override
	public int onStartCommand(Intent intent, int flags, int startId) {
		if (intent != null) {
			progressPath = intent.getStringExtra(EXTRA_PROGRESS_PATH);
			title = intent.getStringExtra(EXTRA_TITLE);
		}
		if (title == null || title.length() == 0) title = "Atlas predecode";
		ensureChannel();

		// 前台化必须尽早完成，否则 startForegroundService 会超时抛异常
		publish(0, 0, 0, false, true);

		if (!running) {
			running = true;
			pollTask = new Runnable() {
				@Override
				public void run() {
					try { tick(); } catch (Throwable t) {}
					if (running) handler.postDelayed(this, POLL_MS);
				}
			};
			handler.post(pollTask);
		}
		// 进程若被系统回收，不自动重建：那时 Haxe 线程已不存在，进度文件会停在旧值
		return START_NOT_STICKY;
	}

	/** 轮询进度文件并更新通知 */
	private void tick() {
		String line = readProgress();
		if (line == null) return;
		String[] p = line.split("\\|");
		if (p.length < 4) return;
		int done = parseInt(p[0]);
		int total = parseInt(p[1]);
		int percent = parseInt(p[2]);
		boolean finished = "1".equals(p[3]);

		publish(percent, done, total, finished, false);

		if (finished) {
			if (finishAt < 0) finishAt = System.currentTimeMillis();
			if (System.currentTimeMillis() - finishAt >= FINISH_HOLD_MS) stopSelfSafely();
		} else {
			finishAt = -1;
		}
	}

	private void publish(int percent, int done, int total, boolean finished, boolean initial) {
		Notification n = buildNotification(percent, done, total, finished);
		try {
			if (initial) {
				if (Build.VERSION.SDK_INT >= 34) {
					startForeground(NOTIFICATION_ID, n,
						ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE);
				} else {
					startForeground(NOTIFICATION_ID, n);
				}
			} else {
				NotificationManager nm =
					(NotificationManager) getSystemService(Context.NOTIFICATION_SERVICE);
				if (nm != null) nm.notify(NOTIFICATION_ID, n);
			}
		} catch (Throwable t) {
			// 兜底：某些 ROM 对带 type 的重载有问题，退回两参数版本
			try { startForeground(NOTIFICATION_ID, n); } catch (Throwable ignored) {}
		}
	}

	private Notification buildNotification(int percent, int done, int total, boolean finished) {
		android.content.Intent launch = getPackageManager().getLaunchIntentForPackage(getPackageName());
		android.app.PendingIntent pi = null;
		if (launch != null) {
			int flags = android.app.PendingIntent.FLAG_UPDATE_CURRENT;
			if (Build.VERSION.SDK_INT >= 31) flags |= android.app.PendingIntent.FLAG_IMMUTABLE;
			launch.addFlags(android.content.Intent.FLAG_ACTIVITY_SINGLE_TOP);
			pi = android.app.PendingIntent.getActivity(this, 0, launch, flags);
		}

		Notification.Builder builder;
		if (Build.VERSION.SDK_INT >= 26)
			builder = new Notification.Builder(this, CHANNEL_ID);
		else
			builder = new Notification.Builder(this);

		String text = finished
			? (done + "/" + total)
			: (percent + "%  (" + done + "/" + total + ")");
		builder.setSmallIcon(android.R.drawable.stat_sys_download)
			.setContentTitle(title)
			.setContentText(text)
			.setProgress(100, finished ? 100 : Math.max(0, Math.min(100, percent)), false)
			.setOngoing(!finished)
			.setAutoCancel(false)
			.setOnlyAlertOnce(true)
			.setCategory(Notification.CATEGORY_PROGRESS);
		if (Build.VERSION.SDK_INT < 26)
			builder.setPriority(Notification.PRIORITY_LOW);
		if (pi != null) builder.setContentIntent(pi);
		return builder.build();
	}

	private void ensureChannel() {
		if (Build.VERSION.SDK_INT < 26) return;
		try {
			NotificationManager nm =
				(NotificationManager) getSystemService(Context.NOTIFICATION_SERVICE);
			if (nm == null) return;
			if (nm.getNotificationChannel(CHANNEL_ID) == null) {
				NotificationChannel ch = new NotificationChannel(CHANNEL_ID, "Background tasks",
					NotificationManager.IMPORTANCE_LOW);
				ch.setDescription("Persistent progress for long-running tasks");
				ch.setSound(null, null);
				ch.enableVibration(false);
				nm.createNotificationChannel(ch);
			}
		} catch (Throwable t) {}
	}

	private String readProgress() {
		if (progressPath == null) return null;
		BufferedReader reader = null;
		try {
			reader = new BufferedReader(new FileReader(progressPath));
			return reader.readLine();
		} catch (Throwable t) {
			return null;
		} finally {
			if (reader != null) {
				try { reader.close(); } catch (Throwable ignored) {}
			}
		}
	}

	private static int parseInt(String s) {
		try { return Integer.parseInt(s.trim()); } catch (Throwable t) { return 0; }
	}

	private void stopSelfSafely() {
		running = false;
		if (handler != null && pollTask != null) handler.removeCallbacks(pollTask);
		try { stopForeground(true); } catch (Throwable t) {}
		releaseWakeLock();
		stopSelf();
	}

	private void releaseWakeLock() {
		if (wakeLock != null) {
			try { if (wakeLock.isHeld()) wakeLock.release(); } catch (Throwable t) {}
			wakeLock = null;
		}
	}

	@Override
	public void onDestroy() {
		running = false;
		if (handler != null && pollTask != null) handler.removeCallbacks(pollTask);
		releaseWakeLock();
		try { stopForeground(true); } catch (Throwable t) {}
		super.onDestroy();
	}

	@Override
	public IBinder onBind(Intent intent) {
		return null;
	}
}

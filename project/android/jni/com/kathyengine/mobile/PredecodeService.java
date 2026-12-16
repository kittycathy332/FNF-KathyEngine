package com.kathyengine.mobile;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Paint;
import android.graphics.drawable.Drawable;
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

	private static final String ACTION_CANCEL = "com.kathyengine.mobile.PREDECODE_CANCEL";
	private static final String ACTION_PAUSE = "com.kathyengine.mobile.PREDECODE_PAUSE";
	private static final String ACTION_RESUME = "com.kathyengine.mobile.PREDECODE_RESUME";

	private static final String CHANNEL_ID = "kathyengine_progress";
	private static final int NOTIFICATION_ID = 0x4B544845;
	private static final long POLL_MS = 300L;
	private static final long FINISH_HOLD_MS = 4000L;

	private Handler handler;
	private Runnable pollTask;
	private PowerManager.WakeLock wakeLock;
	private String progressPath;
	private String controlPath;
	private String title;
	private boolean running = false;
	private long finishAt = -1;
	private Bitmap largeIconCache = null;
	private String lastStatus = "running";
	private boolean lastPaused = false;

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
			String p = intent.getStringExtra(EXTRA_PROGRESS_PATH);
			if (p != null) progressPath = p;
			String t = intent.getStringExtra(EXTRA_TITLE);
			if (t != null && t.length() > 0) title = t;

			// 通知上的取消/暂停/继续按钮：把命令写进控制文件，由 Haxe 解码线程消费
			String action = intent.getAction();
			if (action != null) {
				if (ACTION_CANCEL.equals(action)) writeControl("cancel");
				else if (ACTION_PAUSE.equals(action)) { writeControl("pause"); lastPaused = true; }
				else if (ACTION_RESUME.equals(action)) { writeControl("resume"); lastPaused = false; }
			}
		}
		// 控制文件与进度文件同目录
		if (progressPath != null) {
			java.io.File parent = new java.io.File(progressPath).getParentFile();
			controlPath = (parent != null ? parent.getAbsolutePath() + java.io.File.separator : "")
				+ "predecode_control.txt";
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
		// 新格式第 5 段是 status；旧格式（无此段）按 running 处理
		String status = p.length >= 5 ? p[4] : "running";
		lastStatus = status;
		lastPaused = "paused".equals(status);

		publish(percent, done, total, finished, false);

		if (finished) {
			if (finishAt < 0) finishAt = System.currentTimeMillis();
			if (System.currentTimeMillis() - finishAt >= FINISH_HOLD_MS) stopSelfSafely();
		} else {
			finishAt = -1;
		}
	}

	/** 写控制命令文件（通知按钮 → Haxe 解码线程） */
	private void writeControl(String cmd) {
		if (controlPath == null) return;
		try {
			java.io.FileWriter fw = new java.io.FileWriter(controlPath, false);
			try { fw.write(cmd); } finally { fw.close(); }
		} catch (Throwable t) {}
	}

	/** 构造一个指向本服务 action 的 PendingIntent */
	private android.app.PendingIntent actionIntent(String action, int reqCode) {
		Intent i = new Intent(this, PredecodeService.class);
		i.setAction(action);
		int flags = android.app.PendingIntent.FLAG_UPDATE_CURRENT;
		if (Build.VERSION.SDK_INT >= 31) flags |= android.app.PendingIntent.FLAG_IMMUTABLE;
		return android.app.PendingIntent.getService(this, reqCode, i, flags);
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

	/**
	 * 取得强调色（Material You）：Android 12+ 用系统从壁纸提取的 accent1_600，
	 * 低版本或取色失败回退到固定青蓝。该色用于 largeIcon 圆底和通知进度条。
	 */
	private int getAccentColor() {
		if (Build.VERSION.SDK_INT >= 31) {
			try {
				return getResources().getColor(android.R.color.system_accent1_600, null);
			} catch (Throwable t) {}
		}
		return 0xFF2E8B8B;
	}

	/** 颜色是否偏亮（用于决定箭头画白还是画深，保证对比度） */
	private static boolean isLight(int color) {
		int r = android.graphics.Color.red(color);
		int g = android.graphics.Color.green(color);
		int b = android.graphics.Color.blue(color);
		return (r * 299 + g * 587 + b * 114) / 1000 > 150;
	}

	/**
	 * 通知卡片左侧的大图标（Android 12+ 卡片左侧强制显示 largeIcon/app icon，
	 * smallIcon 只在状态栏）。ic_predecode 是纯白剪影，直接当 largeIcon 在浅色卡片上看不见，
	 * 所以这里合成「强调色圆底 + 箭头」的位图；圆底取系统动态色，箭头按底色明暗选白/深。
	 * 结果缓存复用，避免每次刷新通知都重绘。
	 */
	private Bitmap getLargeIcon() {
		if (largeIconCache != null) return largeIconCache;
		try {
			int size = 96;
			Bitmap bmp = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888);
			Canvas canvas = new Canvas(bmp);

			int accent = getAccentColor();
			Paint bg = new Paint(Paint.ANTI_ALIAS_FLAG);
			bg.setColor(accent);
			canvas.drawCircle(size / 2f, size / 2f, size / 2f, bg);

			Drawable arrow;
			if (Build.VERSION.SDK_INT >= 21)
				arrow = getResources().getDrawable(
					com.kathyengine.data.R.drawable.ic_predecode, null);
			else
				arrow = getResources().getDrawable(
					com.kathyengine.data.R.drawable.ic_predecode);
			if (arrow != null) {
				int pad = 22;
				arrow.setBounds(pad, pad, size - pad, size - pad);
				// 剪影资源本身是白色；底色偏亮时染深色，保证看得清
				arrow.setColorFilter(isLight(accent) ? 0xFF1A1A1A : 0xFFFFFFFF,
					android.graphics.PorterDuff.Mode.SRC_IN);
				arrow.draw(canvas);
			}
			largeIconCache = bmp;
		} catch (Throwable t) {
			largeIconCache = null;
		}
		return largeIconCache;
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

		// 文案跟随任务状态
		boolean cancelled = "cancelled".equals(lastStatus);
		String text;
		if (cancelled) text = getString(com.kathyengine.data.R.string.predecode_notif_cancelled, done);
		else if (finished) text = done + "/" + total;
		else if (lastPaused) text = getString(com.kathyengine.data.R.string.predecode_notif_paused, done, total);
		else text = percent + "%  (" + done + "/" + total + ")";

		builder.setSmallIcon(com.kathyengine.data.R.drawable.ic_predecode)
			.setLargeIcon(getLargeIcon())
			.setContentTitle(title)
			.setContentText(text)
			.setProgress(100, finished ? 100 : Math.max(0, Math.min(100, percent)), false)
			.setOngoing(!finished)
			.setAutoCancel(false)
			.setOnlyAlertOnce(true)
			.setCategory(Notification.CATEGORY_PROGRESS)
			// 通知进度条/徽章跟随 Material You 动态色（API 21+；低版本忽略）
			.setColor(getAccentColor());
		if (Build.VERSION.SDK_INT < 26)
			builder.setPriority(Notification.PRIORITY_LOW);
		if (pi != null) builder.setContentIntent(pi);

		// BigTextStyle：bigText 放简短猫娘文案（不含进度数字、不含 title），
		// 与 contentText 内容不同，展开后是「标题 / 进度 / 猫娘文案」三行，不重复。
		try {
			String flavor;
			if (cancelled)
				flavor = getString(com.kathyengine.data.R.string.predecode_notif_flavor_cancelled);
			else if (finished)
				flavor = getString(com.kathyengine.data.R.string.predecode_notif_flavor_done);
			else if (lastPaused)
				flavor = getString(com.kathyengine.data.R.string.predecode_notif_flavor_paused);
			else
				flavor = getString(com.kathyengine.data.R.string.predecode_notif_flavor_running);
			builder.setStyle(new Notification.BigTextStyle().bigText(flavor));
		} catch (Throwable ignored) {}

		// 取消 / 暂停按钮：仅任务进行中显示；暂停时第二个按钮变「继续」
		// 图标传 null：HyperOS 等 ROM 不渲染自带剪影，纯文字按钮反而正常显示。
		if (!finished && !cancelled) {
			Notification.Action cancelAction = new Notification.Action.Builder(null,
				getString(com.kathyengine.data.R.string.predecode_notif_cancel),
				actionIntent(ACTION_CANCEL, 1)).build();
			Notification.Action pauseAction = new Notification.Action.Builder(null,
				getString(lastPaused
					? com.kathyengine.data.R.string.predecode_notif_resume
					: com.kathyengine.data.R.string.predecode_notif_pause),
				actionIntent(lastPaused ? ACTION_RESUME : ACTION_PAUSE, 2)).build();
			builder.addAction(cancelAction).addAction(pauseAction);
		}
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

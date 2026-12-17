package com.kathyengine.mobile;

import java.util.concurrent.ConcurrentLinkedQueue;

/**
 * Freeplay 试听的进程内状态桥（纯内存，无文件 IO）。
 *
 * 所有 Service 与游戏同进程（Manifest 未声明 android:process），因此 Haxe 通过
 * JNI 直接调用本类写状态/发命令，Java Service 直接读同一份 static 数据刷通知、
 * 处理按钮。彻底取代过去的 freeplay_*.txt 轮询与图标 PNG 落盘。
 *
 * 线程模型：
 * - Haxe 游戏线程写状态 / 推命令；
 * - MediaService 的 Handler 线程读快照刷通知；
 * - NativeAudioService 的 tick 线程读命令、写引擎状态。
 * 因此所有字段 volatile，复合写入用 synchronized(LOCK)。
 *
 * 注意 START_STICKY 限制：进程被杀重启后本类状态全丢（静态字段重置），
 * 此时 Service 读到的都是默认值，会静默等待 Haxe 回前台重推，不会出现脏数据。
 */
public final class FreeplayBridge {
	private FreeplayBridge() {}

	private static final Object LOCK = new Object();

	// 播放模式：0=单曲循环, 1=列表循环, 2=顺序播放（播完末尾停止）。默认列表循环
	private static volatile int playMode = 1;
	public static final int MODE_SINGLE = 0, MODE_LOOP = 1, MODE_SEQUENCE = 2;

	public static void setPlayMode(int m) {
		playMode = (m >= MODE_SINGLE && m <= MODE_SEQUENCE) ? m : MODE_LOOP;
	}
	public static int getPlayMode() { return playMode; }
	public static int cyclePlayMode() { // 通知按钮循环切换
		int next = (playMode + 1) % 3;
		playMode = next;
		return next;
	}

	// ---- 媒体卡片状态（Haxe → MediaService）----
	private static volatile boolean mediaActive = false;
	private static String cardTitle = "";
	private static String cardMod = "";
	private static volatile long cardDuration = 0;
	private static volatile long cardPosition = 0;
	private static volatile boolean cardPlaying = false;
	private static volatile int cardIndex = 0;
	private static volatile int cardTotal = 0;
	// 封面图标：存源文件路径（不复制、不落盘）；MediaService 解码后自己缓存 Bitmap。
	// 路径变化即重解码，因此 stamp 可省——用路径本身当版本。
	private static volatile String cardIconPath = "";

	// ---- 卡片按钮命令（MediaService / 系统媒体键 → Haxe 拉取）----
	private static final ConcurrentLinkedQueue<String> mediaCommands = new ConcurrentLinkedQueue<String>();

	// ---- 原生音频引擎控制（Haxe → NativeAudioService）----
	private static volatile boolean nativeActive = false;
	private static final ConcurrentLinkedQueue<String> nativeCommands = new ConcurrentLinkedQueue<String>();
	// 播放列表：每首一行 title|mod|inst|vocalCandidates(;分隔)
	private static volatile String[] nativeList = new String[0];
	private static volatile int nativeStartIndex = 0;

	// 混音 WAV 缓存目录（唯一必须落盘的东西：WAV 太大不能放内存）。Haxe start 时推一次。
	private static volatile String mixDir = "";

	// ---- 原生引擎状态（NativeAudioService → Haxe）----
	// state: pos|dur|playing|rate|index|err
	private static String nativeState = "0|0|0|1|0|";

	// ===================== 媒体卡片 =====================
	public static void setMediaActive(boolean v) { mediaActive = v; }
	public static boolean isMediaActive() { return mediaActive; }

	public static void updateCard(String title, String mod, long duration, long position,
								  boolean playing, int index, int total) {
		synchronized (LOCK) {
			cardTitle = title == null ? "" : title;
			cardMod = mod == null ? "" : mod;
			cardDuration = duration;
			cardPosition = position;
			cardPlaying = playing;
			cardIndex = index;
			cardTotal = total;
		}
	}

	/** 返回卡片状态快照（供 Service 一次读齐，避免复合字段读到不同步） */
	public static String[] getCardSnapshot() {
		synchronized (LOCK) {
			return new String[] {
				cardTitle, cardMod,
				String.valueOf(cardDuration), String.valueOf(cardPosition),
				cardPlaying ? "1" : "0", String.valueOf(cardIndex), String.valueOf(cardTotal)
			};
		}
	}

	/** 设置封面图标源路径（同进程 Java 可直接解码该文件，不复制、不落盘） */
	public static void setCardIconPath(String path) {
		synchronized (LOCK) { cardIconPath = path == null ? "" : path; }
	}
	public static void clearCardIcon() {
		synchronized (LOCK) { cardIconPath = ""; }
	}
	public static String getCardIconPath() { return cardIconPath; }

	// X 关闭请求：独立标志位，不走命令队列（避免被普通命令消费逻辑吞掉/竞态）
	private static volatile boolean stopRequested = false;
	public static void requestStop() { stopRequested = true; }
	public static boolean isStopRequested() { return stopRequested; }
	public static void clearStopRequest() { stopRequested = false; }

	public static void postMediaCommand(String cmd) {
		if (cmd != null && cmd.length() > 0) mediaCommands.offer(cmd);
	}
	public static String pollMediaCommand() { return mediaCommands.poll(); }
	public static void clearMediaCommands() { mediaCommands.clear(); }

	// ===================== 原生音频引擎 =====================
	public static void setNativeActive(boolean v) { nativeActive = v; }
	public static boolean isNativeActive() { return nativeActive; }

	public static void postNativeCommand(String cmd) {
		if (cmd != null && cmd.length() > 0) nativeCommands.offer(cmd);
	}
	public static String pollNativeCommand() { return nativeCommands.poll(); }
	public static void clearNativeCommands() { nativeCommands.clear(); }

	/** 设置整个播放列表（每首 title|mod|inst|vocal）与起始索引 */
	public static void setNativePlaylist(String[] lines, int startIndex) {
		nativeList = lines == null ? new String[0] : lines.clone();
		nativeStartIndex = startIndex;
	}
	public static String[] getNativePlaylist() { return nativeList; }
	public static int getNativeStartIndex() { return nativeStartIndex; }

	public static void setNativeState(String state) { nativeState = state == null ? "" : state; }
	public static String getNativeState() { return nativeState; }

	public static void setMixDir(String dir) { mixDir = dir == null ? "" : dir; }
	public static String getMixDir() { return mixDir; }

	/** 停止试听时清空所有状态，避免残留 */
	public static void resetAll() {
		synchronized (LOCK) {
			cardTitle = ""; cardMod = "";
			cardDuration = 0; cardPosition = 0; cardPlaying = false;
			cardIndex = 0; cardTotal = 0;
			cardIconPath = "";
		}
		mediaActive = false;
		nativeActive = false;
		mediaCommands.clear();
		nativeCommands.clear();
		nativeList = new String[0];
		nativeState = "0|0|0|1|0|";
	}
}

package com.kathyengine.mobile;

import android.app.Service;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.media.AudioManager;
import android.media.MediaPlayer;
import android.os.IBinder;

import java.io.File;
import java.util.ArrayList;
import java.util.List;

/**
 * Freeplay 试听的 Android 原生音频后端（可寻址 PCM 引擎 + WAV 缓存双路径）。
 *
 * 两条播放路径：
 * - 缓存命中（完整 WAV）：单个 MediaPlayer 秒开，支持即时 seek / 变速；
 * - 缓存 miss：AddressablePcmPlayer 边解码边播（首批 PCM 到位即出声），
 *    PCM 全量驻留内存 → 任意位置即时 seek；同时顺带写 WAV 缓存，下次秒开。
 *
 * 已修复：
 * - 缓存 miss 期 pause/seek 即时生效（不再因 player==null 落空）；
 * - 播完自动下一曲（OnCompletionListener / PCM completion 回调）；
 * - 切歌 / stop 立即取消在途解码线程；
 * - 音频焦点丢失（来电/其他 App）自动暂停；耳机拔出自动暂停；
 * - 媒体卡片「停止」联动：ACTION_STOP 转发到本服务停播放。
 *
 * 通信文件契约保持不变：
 * - ctrl   Haxe→Java：play|index|positionMs|rate / pause / resume / seek|ms / rate|val / next / prev / stop
 * - list   Haxe→Java：每行 title|mod|instPath|vocalCandidates(;分隔)
 * - state  Java→Haxe：pos|dur|playing|rate|index|err
 * - mediaState Java→媒体卡片：title|mod|dur|pos|playing|index|total
 *
 * 前台保活由 FreeplayMediaService 提供，本服务是普通后台 service。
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
	public static final String ACTION_STOP = "com.kathyengine.mobile.NA_STOP";
	public static final String EXTRA_SEEK_POS = "kathyengine_na_seek_pos";

	private static final long TICK_MS = 100L;

	// 状态/控制/列表全部走进程内 FreeplayBridge 内存桥，不再落盘。
	// mixDir（混音 WAV 缓存目录）也从桥读；WAV 太大，是唯一必须落盘的数据。
	private String mixDir;

	private MediaPlayer player;                 // 缓存命中路径
	private AddressablePcmPlayer pcm;           // 缓存 miss 路径
	private boolean usePcm = false;
	private boolean pcmReady = false;
	private float rate = 1.0f;
	private String lastErr = "";
	private int playGeneration = 0;

	private final List<Track> playlist = new ArrayList<Track>();
	private int curIndex = 0;

	private android.os.Handler handler;
	private Runnable tickTask;
	private AudioManager audioManager;
	private AudioManager.OnAudioFocusChangeListener afListener;
	private BroadcastReceiver noisyReceiver;

	private static class Track {
		String title, mod, inst, vocal, icon;
		Track(String t, String m, String i, String v, String ic) { title = t; mod = m; inst = i; vocal = v; icon = ic; }
	}

	@Override public void onCreate() {
		super.onCreate();
		handler = new android.os.Handler(android.os.Looper.getMainLooper());
		audioManager = (AudioManager) getSystemService(Context.AUDIO_SERVICE);
		setupAudioFocus();
		registerNoisyReceiver();
	}

	@Override
	public int onStartCommand(Intent intent, int flags, int startId) {
		if (intent != null) {
			String action = intent.getAction();
			if (ACTION_TOGGLE.equals(action)) toggle();
			else if (ACTION_NEXT.equals(action)) skip(1);
			else if (ACTION_PREV.equals(action)) skip(-1);
			else if (ACTION_PAUSE.equals(action)) pause();
			else if (ACTION_RESUME.equals(action)) resume();
			else if (ACTION_SEEK.equals(action)) seekTo(intent.getLongExtra(EXTRA_SEEK_POS, 0));
			else if (ACTION_STOP.equals(action)) { stopAll(); return START_NOT_STICKY; }
		}
		mixDir = FreeplayBridge.getMixDir();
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

	/** 音频焦点：来电/其他媒体 App 抢占时暂停，避免混音 */
	private void setupAudioFocus() {
		afListener = new AudioManager.OnAudioFocusChangeListener() {
			@Override public void onAudioFocusChange(int focus) {
				if (focus == AudioManager.AUDIOFOCUS_LOSS
					|| focus == AudioManager.AUDIOFOCUS_LOSS_TRANSIENT
					|| focus == AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK) {
					pause();
				}
			}
		};
		try {
			if (audioManager != null)
				audioManager.requestAudioFocus(afListener, AudioManager.STREAM_MUSIC, AudioManager.AUDIOFOCUS_GAIN);
		} catch (Throwable t) {}
	}

	/** 耳机拔出：ACTION_AUDIO_BECOMING_NOISY → 暂停，避免外放打扰 */
	private void registerNoisyReceiver() {
		noisyReceiver = new BroadcastReceiver() {
			@Override public void onReceive(Context context, Intent intent) {
				if (AudioManager.ACTION_AUDIO_BECOMING_NOISY.equals(intent.getAction())) pause();
			}
		};
		try { registerReceiver(noisyReceiver, new IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY)); }
		catch (Throwable t) {}
	}

	private void loadPlaylist() {
		playlist.clear();
		String[] lines = FreeplayBridge.getNativePlaylist();
		for (String line : lines) {
			if (line == null) continue;
			String[] p = line.split("\\|", -1);
			if (p.length >= 4) {
				String icon = p.length >= 5 ? p[4] : "-";
				playlist.add(new Track(p[0], p[1], p[2], p[3], icon));
			}
		}
	}

	private void pollControl() {
		// 从内存桥拉取所有待处理命令（队列，逐条执行，不会像旧文件那样丢命令）
		String raw;
		while ((raw = FreeplayBridge.pollNativeCommand()) != null) {
		if (raw.length() == 0) continue;
		String[] p = raw.split("\\|");
		String cmd = p[0];
		try {
			if ("play".equals(cmd) && p.length >= 4) {
				curIndex = parseInt(p[1]);
				startPlayback(curIndex, parseLong(p[2]), parseFloat(p[3]));
			} else if ("pause".equals(cmd)) pause();
			else if ("resume".equals(cmd)) resume();
			else if ("seek".equals(cmd) && p.length >= 2) seekTo(parseLong(p[1]));
			else if ("rate".equals(cmd) && p.length >= 2) setRateAll(parseFloat(p[1]));
			else if ("next".equals(cmd)) skip(1);
			else if ("prev".equals(cmd)) skip(-1);
			else if ("stop".equals(cmd)) stopAll();
		} catch (Throwable t) {
			lastErr = "err:" + t.getMessage();
		}
		} // end while(pollNativeCommand)
	}

	/**
	 * 起播：缓存命中 → MediaPlayer 秒开；miss → 可寻址 PCM 引擎边解码边播。
	 */
	private void startPlayback(final int index, long positionMs, float playbackRate) {
		stopAll();
		if (index < 0 || index >= playlist.size()) return;
		curIndex = index;
		rate = playbackRate > 0 ? playbackRate : 1.0f;
		final Track t = playlist.get(index);
		// 切歌即更新封面图标：后台自治切歌时 Haxe update 已暂停，
		// 由本引擎从列表里的候选串挑第一个存在的图标路径推给媒体服务。
		String iconPath = pickIcon(t.icon);
		if (iconPath != null) FreeplayBridge.setCardIconPath(iconPath);
		final String vocalPath = pickVocal(t.vocal);
		final int myGen = ++playGeneration;
		final String wav = mixCachePath(t, vocalPath);

		// 缓存命中且完整：MediaPlayer 秒开
		if (wav != null && isValidWav(wav)) {
			usePcm = false;
			lastErr = "";
			playWav(wav, positionMs, myGen);
			return;
		}
		// 存在但不合法（半截/损坏）：删掉重混
		if (wav != null && new File(wav).exists()) {
			try { new File(wav).delete(); } catch (Throwable th) {}
		}
		if (wav == null) { lastErr = "mix_fail"; return; }

		// 缓存 miss：可寻址 PCM 引擎边解码边播，无需等整首混完
		usePcm = true;
		pcmReady = false;
		lastErr = "mixing";
		final long pos = positionMs;
		pcm = new AddressablePcmPlayer(new AddressablePcmPlayer.Listener() {
			@Override public void onReady(int sampleRate, int channels, long durationMs) {
				if (myGen == playGeneration) { pcmReady = true; lastErr = ""; }
			}
			@Override public void onCompletion() {
				// 播放线程回调：post 到主线程切歌，避免在当前播放线程里 stop 自己
				if (myGen == playGeneration) handler.post(new Runnable() {
					@Override public void run() { if (myGen == playGeneration) onTrackComplete(); }
				});
			}
			@Override public void onError(String err) {
				if (myGen == playGeneration) lastErr = err;
			}
		});
		pcm.start(t.inst, vocalPath, wav, pos, rate);
	}

	private String mixCachePath(Track t, String vocalPath) {
		if (mixDir == null) return null;
		File dir = new File(mixDir);
		if (!dir.exists()) dir.mkdirs();
		long instMod = new File(t.inst).lastModified();
		long vocMod = (vocalPath != null) ? new File(vocalPath).lastModified() : 0L;
		String key = "mix_" + Math.abs((t.title + t.inst).hashCode()) + "_" + instMod + "_" + vocMod + ".wav";
		return new File(dir, key).getAbsolutePath();
	}

	/** 校验 WAV 缓存是否完整 */
	private static boolean isValidWav(String path) {
		java.io.RandomAccessFile raf = null;
		try {
			File f = new File(path);
			if (!f.exists() || f.length() < 45) return false;
			raf = new java.io.RandomAccessFile(f, "r");
			byte[] h = new byte[44];
			raf.readFully(h);
			if (!"RIFF".equals(new String(h, 0, 4, "US-ASCII"))
				|| !"WAVE".equals(new String(h, 8, 4, "US-ASCII"))
				|| !"data".equals(new String(h, 36, 4, "US-ASCII"))) return false;
			long dataSize = le32(h, 40) & 0xFFFFFFFFL;
			if (dataSize <= 0) return false;
			return f.length() >= 44L + dataSize;
		} catch (Throwable t) {
			return false;
		} finally {
			try { if (raf != null) raf.close(); } catch (Throwable t) {}
		}
	}
	private static int le32(byte[] b, int o) {
		return (b[o] & 0xFF) | ((b[o+1] & 0xFF) << 8) | ((b[o+2] & 0xFF) << 16) | ((b[o+3] & 0xFF) << 24);
	}

	private void playWav(final String wav, final long positionMs, final int myGen) {
		try {
			MediaPlayer mp = new MediaPlayer();
			mp.setAudioStreamType(AudioManager.STREAM_MUSIC);
			mp.setDataSource(wav);
			setRate(mp, rate);
			mp.setOnPreparedListener(new MediaPlayer.OnPreparedListener() {
				@Override public void onPrepared(MediaPlayer m) {
					try {
						int dur = m.getDuration();
						int seekTo = (int) Math.max(0, Math.min(positionMs, dur > 0 ? dur - 1 : positionMs));
						if (seekTo > 0) m.seekTo(seekTo);
					} catch (Throwable th) {}
					try { m.start(); } catch (Throwable th) {}
				}
			});
			mp.setOnCompletionListener(new MediaPlayer.OnCompletionListener() {
				@Override public void onCompletion(MediaPlayer m) {
					if (myGen == playGeneration) onTrackComplete(); // 按播放模式处理播完
				}
			});
			mp.setOnErrorListener(new MediaPlayer.OnErrorListener() {
				@Override public boolean onError(MediaPlayer mp, int what, int extra) {
					if (myGen == playGeneration) lastErr = "media_err:" + what + "/" + extra;
					return true;
				}
			});
			mp.prepareAsync();
			if (myGen == playGeneration) {
				player = mp;
				lastErr = "";
			} else {
				try { mp.release(); } catch (Throwable ignore) {}
			}
		} catch (Throwable th) {
			if (myGen == playGeneration) lastErr = "play_err:" + th.getMessage();
		}
	}

	private void skip(int delta) {
		if (playlist.isEmpty()) return;
		int next = (curIndex + delta) % playlist.size();
		if (next < 0) next += playlist.size();
		startPlayback(next, 0, rate);
	}

	/** 一首播完：按播放模式决定行为（手动切歌仍用 skip，不受此限） */
	private void onTrackComplete() {
		if (playlist.isEmpty()) return;
		int mode = FreeplayBridge.getPlayMode();
		if (mode == FreeplayBridge.MODE_SINGLE) {
			// 单曲循环：从头重播当前曲
			startPlayback(curIndex, 0, rate);
		} else if (mode == FreeplayBridge.MODE_SEQUENCE && curIndex >= playlist.size() - 1) {
			// 顺序播放且已是最后一首：停止，不切歌
			stopAll();
			lastErr = "";
		} else {
			// 列表循环：下一首（末尾回绕由 skip 的取模处理）
			skip(1);
		}
	}

	private void toggle() { if (isPlayingNow()) pause(); else resume(); }

	private boolean isPlayingNow() {
		if (usePcm && pcm != null) return pcm.isPlaying();
		if (player != null) { try { return player.isPlaying(); } catch (Throwable t) {} }
		return false;
	}

	private void pause() {
		if (usePcm && pcm != null) { pcm.pause(); return; }
		if (player != null) { try { if (player.isPlaying()) player.pause(); } catch (Throwable t) {} }
	}

	private void resume() {
		if (usePcm && pcm != null) { pcm.resume(); return; }
		if (player != null) { try { if (!player.isPlaying()) player.start(); } catch (Throwable t) {} }
	}

	private void seekTo(long ms) {
		if (usePcm && pcm != null) { pcm.seekTo(ms); return; }
		if (player != null) {
			try { long d = player.getDuration(); player.seekTo((int) Math.max(0, Math.min(ms, d > 0 ? d - 1 : ms))); }
			catch (Throwable t) {}
		}
	}

	private void setRateAll(float r) {
		rate = r > 0 ? r : 1.0f;
		if (usePcm && pcm != null) { pcm.setRate(rate); return; }
		if (player != null) setRate(player, rate);
	}

	private void setRate(MediaPlayer mp, float r) {
		try {
			if (android.os.Build.VERSION.SDK_INT >= 23) {
				android.media.PlaybackParams pp = mp.getPlaybackParams();
				pp.setSpeed(r); pp.setPitch(r);
				mp.setPlaybackParams(pp);
			}
		} catch (Throwable t) {}
	}

	private void stopAll() {
		playGeneration++;
		if (pcm != null) { pcm.stop(); pcm = null; }
		if (player != null) {
			try { if (player.isPlaying()) player.stop(); } catch (Throwable t) {}
			try { player.release(); } catch (Throwable t) {}
			player = null;
		}
		pcmReady = false;
	}

	/** Java→Haxe 状态：pos|dur|playing|rate|index|err */
	private void writeState() {
		long pos = 0, dur = 0;
		boolean playing = false;
		if (usePcm && pcm != null) {
			pos = pcm.positionMs();
			dur = pcm.durationMs();
			playing = pcm.isPlaying();
			if (!pcmReady && lastErr.length() == 0) lastErr = "mixing";
			if (pcmReady && "mixing".equals(lastErr)) lastErr = "";
		} else if (player != null) {
			try { pos = player.getCurrentPosition(); dur = player.getDuration(); playing = player.isPlaying(); }
			catch (Throwable t) {}
		}
		FreeplayBridge.setNativeState(pos + "|" + dur + "|" + (playing ? "1" : "0") + "|" + rate + "|" + curIndex + "|" + lastErr);
	}

	/** 媒体卡片：写内存桥快照（原生后端用 Java 真实进度，后台实时更新） */
	private void writeMediaState() {
		long pos = 0, dur = 0;
		boolean playing = false;
		if (usePcm && pcm != null) {
			pos = pcm.positionMs();
			dur = pcm.durationMs();
			playing = pcm.isPlaying();
		} else if (player != null) {
			try { pos = player.getCurrentPosition(); dur = player.getDuration(); playing = player.isPlaying(); }
			catch (Throwable t) {}
		}
		String title = "", mod = "";
		if (curIndex >= 0 && curIndex < playlist.size()) {
			Track t = playlist.get(curIndex);
			title = t.title != null ? t.title : "";
			mod = t.mod != null ? t.mod : "";
		}
		FreeplayBridge.updateCard(title, mod, dur, pos, playing, curIndex, playlist.size());
	}

	/** 从 ';' 分隔的人声候选中挑第一个存在的 */
	private static String pickVocal(String field) {
		return pickFirstExisting(field);
	}

	/** 从 ';' 分隔的候选路径里挑第一个存在的文件（图标候选串同款逻辑） */
	private static String pickIcon(String field) {
		return pickFirstExisting(field);
	}

	private static String pickFirstExisting(String field) {
		if (field == null || field.length() == 0 || "-".equals(field)) return null;
		String[] cands = field.split(";");
		for (String c : cands) {
			if (c != null && c.length() > 0 && new File(c).exists()) return c;
		}
		return null;
	}

	/** WAV 体积大（约 30MB/首），只保留最近 6 个混音缓存 */
	private static void trimMixCache(File dir) {
		try {
			File[] files = dir.listFiles();
			if (files == null || files.length <= 6) return;
			java.util.Arrays.sort(files, new java.util.Comparator<File>() {
				@Override public int compare(File a, File b) {
					long d = a.lastModified() - b.lastModified();
					return d < 0 ? -1 : (d > 0 ? 1 : 0);
				}
			});
			for (int i = 0; i < files.length - 6; i++) {
				try { files[i].delete(); } catch (Throwable t) {}
			}
		} catch (Throwable t) {}
	}

	private static long parseLong(String s) { try { return Long.parseLong(s.trim()); } catch (Throwable t) { return 0; } }
	private static float parseFloat(String s) { try { return Float.parseFloat(s.trim()); } catch (Throwable t) { return 1.0f; } }
	private static int parseInt(String s) { try { return Integer.parseInt(s.trim()); } catch (Throwable t) { return 0; } }

	@Override public void onDestroy() {
		if (tickTask != null) { handler.removeCallbacks(tickTask); tickTask = null; }
		stopAll();
		try {
			if (audioManager != null && afListener != null)
				audioManager.abandonAudioFocus(afListener);
		} catch (Throwable t) {}
		try { if (noisyReceiver != null) unregisterReceiver(noisyReceiver); } catch (Throwable t) {}
		super.onDestroy();
	}
	@Override public IBinder onBind(Intent intent) { return null; }
}

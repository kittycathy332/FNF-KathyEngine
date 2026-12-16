package com.kathyengine.mobile;

import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.media.AudioFormat;
import android.media.AudioManager;
import android.media.AudioTrack;
import android.media.MediaPlayer;
import android.os.IBinder;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileReader;
import java.io.FileWriter;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Freeplay 试听的 Android 原生音频后端（预混音单轨版）。
 *
 * 关键改变：Inst + 人声在后台用 AudioMixer 预混成一条 WAV，用「单个 MediaPlayer」播放。
 * 单轨 = 绝对同步：无双轨时钟漂移、无 seek 竞态、无纠偏卡顿。
 *
 * 缓存：混音 WAV 放在 list 同目录 native_mix/ 下，文件名含源文件修改时间，
 * 源未变则复用。首次混音需几秒。
 *
 * 通信：
 * - Haxe→Java 控制 ctrl：play|index|positionMs|rate / pause / resume / seek|ms / rate|val / next / prev / stop
 * - Haxe→Java 列表 list：每行 title|mod|instPath|vocalCandidates(;分隔)
 * - Java→Haxe 状态 state：pos|dur|playing|rate|index|err（err 含 mixing/mix_fail）
 * - Java→媒体卡片 mediaState：title|mod|dur|pos|playing|index|total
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
	public static final String EXTRA_SEEK_POS = "kathyengine_na_seek_pos";

	private static final long TICK_MS = 100L;

	private String ctrlPath;
	private String statePath;
	private String listPath;
	private String mediaStatePath;
	private String mixDir;

	private MediaPlayer player;
	private float rate = 1.0f;
	private String lastCtrlRaw = "";
	private String lastErr = "";
	private int playGeneration = 0;

	// 流式播放（缓存 miss 时边解码边播）
	private AudioTrack streamTrack;
	private AtomicBoolean streamCancel = new AtomicBoolean(false);
	private volatile boolean streaming = false;
	private volatile long streamPosUs = 0;      // 已送 AudioTrack 的音频时长(us)
	private volatile long positionMsBase = 0;   // 流式起播的绝对位置(ms)
	private volatile long streamDurMs = 0;      // 流式阶段的总时长(从原文件读)
	private volatile long pendingSeekMs = -1;   // >=0 表示流式期间收到 seek，混完后从此处播
	private volatile boolean streamPlayStopped = false; // seek 后停止喂 AudioTrack，让混音全速跑完
	private volatile long streamPausedAt = 0;   // 暂停时刻(用于估算已播位置)
	private int streamSampleRate = 44100;
	private int streamChannels = 2;
	private volatile boolean pendingPauseAfterSwitch = false;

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
			if (listPath != null) {
				java.io.File parent = new java.io.File(listPath).getParentFile();
				if (parent != null) mixDir = new java.io.File(parent, "native_mix").getAbsolutePath();
			}
			String action = intent.getAction();
			if (ACTION_TOGGLE.equals(action)) toggle();
			else if (ACTION_NEXT.equals(action)) skip(1);
			else if (ACTION_PREV.equals(action)) skip(-1);
			else if (ACTION_PAUSE.equals(action)) pause();
			else if (ACTION_RESUME.equals(action)) resume();
			else if (ACTION_SEEK.equals(action)) {
				long pos = intent.getLongExtra(EXTRA_SEEK_POS, 0);
				seekTo(pos);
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
			else if ("seek".equals(cmd) && p.length >= 2) seekTo(parseLong(p[1]));
			else if ("rate".equals(cmd) && p.length >= 2) setRateAll(parseFloat(p[1]));
			else if ("next".equals(cmd)) skip(1);
			else if ("prev".equals(cmd)) skip(-1);
			else if ("stop".equals(cmd)) stopAll();
		} catch (Throwable t) {
			lastErr = "err:" + t.getMessage();
		}
	}

	/**
	 * 起播：缓存命中直接 MediaPlayer 秒开；miss 则后台并行混完整首再播。
	 * 单轨 MediaPlayer 播放 = 拖动永远即时、同步完美、无流式副作用。
	 */
	private void startPlayback(final int index, final long positionMs, float playbackRate) {
		stopAll();
		if (index < 0 || index >= playlist.size()) return;
		curIndex = index;
		rate = playbackRate > 0 ? playbackRate : 1.0f;
		final Track t = playlist.get(index);
		final String vocalPath = pickVocal(t.vocal);
		final int myGen = ++playGeneration;
		final String wav = mixCachePath(t, vocalPath);

		// 缓存命中且完整：秒开
		if (wav != null && isValidWav(wav)) {
			lastErr = "";
			playWav(wav, positionMs, myGen);
			return;
		}
		// 存在但不合法（半截/损坏）：删掉重混
		if (wav != null && new File(wav).exists()) {
			try { new File(wav).delete(); } catch (Throwable th) {}
		}
		if (wav == null) { lastErr = "mix_fail"; return; }

		// 缓存 miss：后台并行混完整首（优化后约几秒），完成后 MediaPlayer 播放
		lastErr = "mixing";
		new Thread(new Runnable() {
			@Override public void run() {
				boolean ok = AudioMixer.mix(t.inst, vocalPath, wav);
				if (myGen != playGeneration) return; // 期间切歌了
				if (!ok) { lastErr = "mix_fail"; return; }
				trimMixCache(new File(mixDir));
				playWav(wav, positionMs, myGen);
			}
		}, "kathy-na-mix").start();
	}

	/** 校验 WAV 缓存是否完整：RIFF/WAVE/data 头合法 + 头里的 data size 与文件长度吻合 */
	private static boolean isValidWav(String path) {
		java.io.RandomAccessFile raf = null;
		try {
			File f = new File(path);
			if (!f.exists() || f.length() < 45) return false;
			raf = new java.io.RandomAccessFile(f, "r");
			byte[] h = new byte[44];
			raf.readFully(h);
			String riff = new String(h, 0, 4, "US-ASCII");
			String wave = new String(h, 8, 4, "US-ASCII");
			String data = new String(h, 36, 4, "US-ASCII");
			if (!"RIFF".equals(riff) || !"WAVE".equals(wave) || !"data".equals(data)) return false;
			long dataSize = le32(h, 40) & 0xFFFFFFFFL;
			if (dataSize <= 0) return false;
			return f.length() >= 44L + dataSize; // 数据区完整
		} catch (Throwable t) {
			return false;
		} finally {
			try { if (raf != null) raf.close(); } catch (Throwable t) {}
		}
	}
	private static int le32(byte[] b, int o) {
		return (b[o] & 0xFF) | ((b[o+1] & 0xFF) << 8) | ((b[o+2] & 0xFF) << 16) | ((b[o+3] & 0xFF) << 24);
	}

	/** 用 MediaPlayer 播放完整 WAV（缓存命中或流式混完后调用） */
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
					if (pendingPauseAfterSwitch) {
						pendingPauseAfterSwitch = false;
						try { if (m.isPlaying()) m.pause(); } catch (Throwable th) {}
					}
				}
			});
			mp.setOnErrorListener(errListener);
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

	/** 流式：AudioTrack 边解码边播，同时写 WAV；完成后切 MediaPlayer */
	private void startStreaming(final Track t, final String vocalPath, final String wavPath,
								final long positionMs, final int myGen) {
		if (wavPath == null) { lastErr = "mix_fail"; return; }
		final AtomicBoolean cancel = new AtomicBoolean(false);
		streamCancel = cancel;
		streaming = true;
		streamPosUs = 0;
		positionMsBase = positionMs;
		streamPausedAt = 0; // 防止上一首的暂停态残留，导致解码闸门永久阻塞
		streamPlayStopped = false;
		pendingSeekMs = -1;
		lastErr = "mixing";
		// 读原曲时长供进度条显示（流式阶段 WAV 头未完成，拿不到时长）
		streamDurMs = 0;
		try {
			android.media.MediaMetadataRetriever mmr = new android.media.MediaMetadataRetriever();
			mmr.setDataSource(t.inst);
			String d = mmr.extractMetadata(android.media.MediaMetadataRetriever.METADATA_KEY_DURATION);
			if (d != null) streamDurMs = Long.parseLong(d);
			mmr.release();
		} catch (Throwable th) {}

		new Thread(new Runnable() {
			@Override public void run() {
				final StreamingMixer.WavWriter[] holder = new StreamingMixer.WavWriter[1];

				boolean ok = StreamingMixer.stream(t.inst, vocalPath, new StreamingMixer.PcmSink() {
					@Override public void onFormat(int sampleRate, int channels) {
						streamSampleRate = sampleRate;
						streamChannels = channels;
						// 格式已知后才建 WavWriter
						try { holder[0] = new StreamingMixer.WavWriter(wavPath, sampleRate, channels); }
						catch (Throwable th) { if (myGen == playGeneration) lastErr = "wav_err:" + th.getMessage(); }
						// 建 AudioTrack
						int chCfg = channels >= 2 ? AudioFormat.CHANNEL_OUT_STEREO : AudioFormat.CHANNEL_OUT_MONO;
						int minBuf = AudioTrack.getMinBufferSize(sampleRate, chCfg, AudioFormat.ENCODING_PCM_16BIT);
						int buf = Math.max(minBuf * 2, sampleRate * channels * 2 / 4); // 约 250ms
						try {
							AudioTrack at = new AudioTrack(AudioManager.STREAM_MUSIC, sampleRate, chCfg,
								AudioFormat.ENCODING_PCM_16BIT, buf, AudioTrack.MODE_STREAM);
							at.play();
							if (myGen == playGeneration) { streamTrack = at; lastErr = ""; }
							else { at.release(); }
						} catch (Throwable th) {
							if (myGen == playGeneration) lastErr = "atrack_err:" + th.getMessage();
						}
					}
					@Override public boolean onChunk(short[] pcm, int len) {
						// 暂停闸门：暂停时阻塞解码线程，不再继续解码/写盘/喂数据，
						// 避免"暂停后整首已解码完、恢复时跳到末尾"。等恢复或取消才继续。
						while (streamPausedAt != 0 && !cancel.get() && myGen == playGeneration) {
							try { Thread.sleep(30); } catch (InterruptedException e) { return false; }
						}
						if (cancel.get() || myGen != playGeneration) return false;
						if (holder[0] != null) { try { holder[0].write(pcm, len); } catch (Throwable th) {} }
						if (!streamPlayStopped) {
							AudioTrack at = streamTrack;
							if (at != null) { try { at.write(pcm, 0, len); } catch (Throwable th) {} }
							streamPosUs += (long) len / Math.max(1, streamChannels) * 1000000L / streamSampleRate;
						}
						return true;
					}
				}, cancel);

				// 收尾
				if (myGen != playGeneration) {
					if (holder[0] != null) holder[0].abort();
					return;
				}
				if (holder[0] != null) {
					// seek 时混音仍全速跑完(ok=true、cancel 未置)，正常 finish
					if (ok && !cancel.get()) holder[0].finish();
					else holder[0].abort();
				}
				if (pendingSeekMs >= 0 && ok && myGen == playGeneration) {
					// seek 触发的混完：停 AudioTrack，用 MediaPlayer 从目标位置播
					long target = pendingSeekMs;
					pendingSeekMs = -1;
					AudioTrack at = streamTrack;
					if (at != null) { try { at.stop(); } catch (Throwable t) {} try { at.release(); } catch (Throwable t) {} streamTrack = null; }
					streaming = false;
					streamPlayStopped = false;
					lastErr = "";
					trimMixCache(new File(mixDir));
					playWav(wavPathOf(t, vocalPath), target, myGen);
					return;
				}
				if (!ok || cancel.get()) {
					// 非取消的失败要明确标记，避免静默卡在 0:00/暂停态
					if (myGen == playGeneration && !cancel.get() && (lastErr == null || lastErr.length() == 0))
						lastErr = "mix_fail";
					AudioTrack at = streamTrack;
					if (at != null) { try { at.stop(); } catch (Throwable t) {} try { at.release(); } catch (Throwable t) {} streamTrack = null; }
					streaming = false;
					return;
				}
				// 混音写完 WAV 后不切 MediaPlayer：AudioTrack.write 在缓冲满时阻塞，
				// 会按实时速度自然播完整首。切换反而可能因缓冲未播完而错位。
				// 缓存已生成，下次再播（或切回来）自动走 MediaPlayer 秒开，支持 seek/变速。
				// 等缓冲排空后释放 AudioTrack（约 400ms）。
				streaming = false;
				streamPausedAt = 0;
				lastErr = "";
				trimMixCache(new File(mixDir));
				try { Thread.sleep(400); } catch (InterruptedException e) {}
				if (myGen == playGeneration && streamTrack != null) {
					AudioTrack at = streamTrack;
					try { at.stop(); } catch (Throwable t) {}
					try { at.release(); } catch (Throwable t) {}
					streamTrack = null;
				}
			}
		}, "kathy-na-stream").start();
	}

	/** 计算混音缓存文件路径（不触发混音） */
	private String mixCachePath(Track t, String vocalPath) {
		if (mixDir == null) return null;
		File dir = new File(mixDir);
		if (!dir.exists()) dir.mkdirs();
		long instMod = new File(t.inst).lastModified();
		long vocMod = (vocalPath != null) ? new File(vocalPath).lastModified() : 0L;
		String key = "mix_" + Math.abs((t.title + t.inst).hashCode()) + "_" + instMod + "_" + vocMod + ".wav";
		return new File(dir, key).getAbsolutePath();
	}

	/** 与 mixCachePath 相同的路径（收尾切 MediaPlayer 用） */
	private String wavPathOf(Track t, String vocalPath) { return mixCachePath(t, vocalPath); }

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

	private MediaPlayer.OnErrorListener errListener = new MediaPlayer.OnErrorListener() {
		@Override public boolean onError(MediaPlayer mp, int what, int extra) {
			lastErr = "media_err:" + what + "/" + extra;
			return true;
		}
	};

	private void skip(int delta) {
		if (playlist.isEmpty()) return;
		int next = (curIndex + delta) % playlist.size();
		if (next < 0) next += playlist.size();
		startPlayback(next, 0, rate);
	}

	private void toggle() {
		boolean playing = isPlayingNow();
		if (playing) pause(); else resume();
	}
	/** 流式是否活跃（含 AudioTrack 尚未创建的启动窗口） */
	private boolean isStreamActive() { return streaming || streamTrack != null; }

	private boolean isPlayingNow() {
		if (isStreamActive()) return streamPausedAt == 0;
		if (player != null) { try { return player.isPlaying(); } catch (Throwable t) {} }
		return false;
	}
	private void pause() {
		if (isStreamActive()) {
			if (streamPausedAt == 0) streamPausedAt = System.currentTimeMillis();
			AudioTrack at = streamTrack;
			if (at != null) { try { at.pause(); } catch (Throwable t) {} }
			return;
		}
		if (player != null) { try { if (player.isPlaying()) player.pause(); } catch (Throwable t) {} }
	}
	private void resume() {
		if (isStreamActive()) {
			streamPausedAt = 0;
			AudioTrack at = streamTrack;
			if (at != null) { try { at.play(); } catch (Throwable t) {} }
			return;
		}
		if (player != null) { try { if (!player.isPlaying()) player.start(); } catch (Throwable t) {} }
	}
	private void seekTo(long ms) {
		if (isStreamActive()) {
			// 流式这一遍无法随机跳转：记下目标位置，停掉 AudioTrack 声音，
			// 但让后台继续把 WAV 混完；混完收尾时检测 pendingSeekMs 用 MediaPlayer 从该处播。
			pendingSeekMs = Math.max(0, ms);
			streamPausedAt = 0;      // 解除暂停闸门
			streamPlayStopped = true; // 不再喂 AudioTrack，混音全速跑完
			AudioTrack at = streamTrack;
			if (at != null) { try { at.pause(); } catch (Throwable t) {} }
			return;
		}
		if (player != null) {
			try { long d = player.getDuration(); player.seekTo((int) Math.max(0, Math.min(ms, d > 0 ? d - 1 : ms))); }
			catch (Throwable t) {}
		}
	}
	private void setRateAll(float r) {
		rate = r > 0 ? r : 1.0f;
		if (isStreamActive()) {
			AudioTrack at = streamTrack;
			if (at != null) { try { at.setPlaybackRate((int) (streamSampleRate * rate)); } catch (Throwable t) {} }
			return;
		}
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
		streamCancel.set(true); // 取消进行中的流式混音
		AudioTrack at = streamTrack;
		if (at != null) {
			try { at.stop(); } catch (Throwable t) {}
			try { at.release(); } catch (Throwable t) {}
			streamTrack = null;
		}
		streaming = false;
		streamPausedAt = 0;
		if (player != null) {
			try { if (player.isPlaying()) player.stop(); } catch (Throwable t) {}
			try { player.release(); } catch (Throwable t) {}
			player = null;
		}
	}

	/** Java→Haxe 状态：pos|dur|playing|rate|index|err */
	private void writeState() {
		long pos = 0, dur = 0;
		boolean playing = false;
		if (pendingSeekMs >= 0) {
			// seek 跳转中：显示目标位置，等混完切 MediaPlayer
			pos = pendingSeekMs;
			dur = streamDurMs;
			playing = false;
		} else if (streamTrack != null) {
			pos = positionMsBase + streamPosUs / 1000L;
			dur = streamDurMs;
			playing = (streamPausedAt == 0);
		} else if (player != null) {
			try { pos = player.getCurrentPosition(); dur = player.getDuration(); playing = player.isPlaying(); }
			catch (Throwable t) {}
		}
		writeLine(statePath, pos + "|" + dur + "|" + (playing ? "1" : "0") + "|" + rate + "|" + curIndex + "|" + lastErr);
	}

	/** 媒体卡片：title|mod|dur|pos|playing|index|total */
	private void writeMediaState() {
		if (mediaStatePath == null) return;
		long pos = 0, dur = 0;
		boolean playing = false;
		if (pendingSeekMs >= 0) {
			pos = pendingSeekMs;
			dur = streamDurMs;
			playing = false;
		} else if (streamTrack != null) {
			pos = positionMsBase + streamPosUs / 1000L;
			dur = streamDurMs;
			playing = (streamPausedAt == 0);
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
		writeLine(mediaStatePath, title + "|" + mod + "|" + dur + "|" + pos + "|"
			+ (playing ? "1" : "0") + "|" + curIndex + "|" + playlist.size());
	}

	/** 从 ';' 分隔的人声候选中挑第一个存在的 */
	private static String pickVocal(String field) {
		if (field == null || field.length() == 0 || "-".equals(field)) return null;
		String[] cands = field.split(";");
		for (String c : cands) {
			if (c != null && c.length() > 0 && new File(c).exists()) return c;
		}
		return null;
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

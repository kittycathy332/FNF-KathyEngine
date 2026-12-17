package com.kathyengine.mobile;

import android.media.AudioFormat;
import android.media.AudioManager;
import android.media.AudioTrack;
import android.media.MediaMetadataRetriever;
import android.os.Process;

import java.util.ArrayList;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * 可寻址 PCM 播放引擎（Freeplay 原生试听后端）。
 *
 * 设计目标：同时满足「尽快出声」与「任意位置即时 seek」——
 * - 解码线程全速把 Inst + 人声解成 PCM16 并逐采样叠加，写入【内存可随机访问缓冲】，
 *   同时顺序写 WAV 缓存（下次命中走 MediaPlayer 秒开）；
 * - 播放线程用 AudioTrack(MODE_STREAM) 从缓冲的「读游标」取数喂给音频硬件；
 * - seek 只需移动读游标 + AudioTrack.flush()，不重新解码、不等待——这是关键；
 * - 首批 PCM 到位（约几十毫秒）即可开播，无需等整首混完。
 *
 * 内存：混合后单轨 PCM 常驻，立体声 44.1kHz 约 1.59MB/秒（5 分钟约 48MB）。
 * 现代 Android 设备可承受；stop() 时整体释放。
 *
 * 变速基于 AudioTrack.setPlaybackRate（与项目既有「变速变调」行为一致）。
 */
public final class AddressablePcmPlayer {
	private static final int BLOCK_SAMPLES = 8192; // 每块交错采样数
	private static final int READ_SAMPLES = 8192;  // 每次喂给 AudioTrack 的采样数

	public interface Listener {
		/** 音频格式与首批数据就绪，可以开始推进进度 */
		void onReady(int sampleRate, int channels, long durationMs);
		/** PCM 播放到结尾 */
		void onCompletion();
		/** 解码或播放失败（非取消） */
		void onError(String err);
	}

	private final Listener listener;
	private final AtomicBoolean cancel = new AtomicBoolean(false);
	private final PcmStore store = new PcmStore();

	private volatile boolean started = false;
	private volatile boolean paused = false;
	private volatile boolean decodeDone = false;
	private volatile boolean playing = false;
	private volatile int sampleRate = 44100;
	private volatile int channels = 2;
	private volatile long durationMs = 0;
	private volatile long readCursor = 0;  // 交错采样索引（媒体时间位置）
	private volatile long startPosMs = 0;  // 起播位置，格式确定后按真实采样率换算
	private volatile int seekGen = 0;
	private volatile float rate = 1f;
	private volatile String lastErr = "";

	private AudioTrack track;
	private Thread decodeThread;
	private Thread playThread;
	private StreamingMixer.WavWriter wav;

	public AddressablePcmPlayer(Listener listener) {
		this.listener = listener;
	}

	/** 开始解码并播放。startPosMs 为媒体时间起点，wavPath 为顺带生成的缓存文件（可为 null） */
	public void start(final String instPath, final String vocalPath, final String wavPath,
					  long startPosMs, float playbackRate) {
		if (started) return;
		started = true;
		rate = playbackRate > 0 ? playbackRate : 1f;
		this.startPosMs = Math.max(0, startPosMs);
		readCursor = 0; // 格式在 onFormat 确定后再按真实采样率换算
		lastErr = "";
		// 注意：readDuration 用 MediaMetadataRetriever 打开 OGG，首次冷启动可能耗时几十~几百 ms。
		// 绝不能在主线程（pollControl 跑在 Service 主线程）同步做——那是首次按预览卡一阵的元凶。
		// 移到 decode 线程里异步算，durationMs 是 volatile，onFormat/onReady 时已就绪。

		decodeThread = new Thread(new Runnable() {
			@Override public void run() {
				// 提权到音频线程优先级：默认优先级在大小核调度下容易被丢到小核、频率拉不满，
				// 导致编码追不上播放。THREAD_PRIORITY_AUDIO(-16) 让系统优先调度并拉高频率。
				boostSelf();
				boolean ok = false;
				try {
					// 异步探测时长（不阻塞调用线程）
					durationMs = readDuration(instPath);
					if (wavPath != null && wavPath.length() > 0)
						wav = new StreamingMixer.WavWriter(wavPath, sampleRate, channels);
					ok = StreamingMixer.stream(instPath, vocalPath, new StreamingMixer.PcmSink() {
						@Override public void onFormat(int sr, int ch) {
							sampleRate = sr;
							channels = ch;
							readCursor = startPosMs * sr / 1000L * ch;
							createTrack(sr, ch);
							try { if (listener != null) listener.onReady(sr, ch, durationMs); } catch (Throwable t) {}
						}
						@Override public boolean onChunk(short[] pcm, int len) {
							if (cancel.get()) return false;
							// 先写内存缓冲（播放线程依赖，尽快可见），再写 WAV 缓存
							store.append(pcm, len);
							if (wav != null) { try { wav.write(pcm, len); } catch (Throwable t) {} }
							return true;
						}
					}, cancel);
				} catch (Throwable t) {
					lastErr = "decode_err:" + t.getMessage();
					ok = false;
				}
				if (ok && !cancel.get()) {
					if (wav != null) { try { wav.finish(); } catch (Throwable t) {} wav = null; }
				} else if (wav != null) {
					wav.abort(); // 删除半截文件，避免被当作有效缓存命中
					wav = null;
				}
				decodeDone = true;
				if (!cancel.get() && !ok) {
					lastErr = lastErr.length() > 0 ? lastErr : "mix_fail";
					try { if (listener != null) listener.onError(lastErr); } catch (Throwable t) {}
				}
			}
		}, "kathy-pcm-decode");

		playThread = new Thread(new Runnable() {
			@Override public void run() {
				boostSelf(); // AudioTrack 喂数也要及时，避免 underrun 卡顿
				short[] buf = new short[READ_SAMPLES];
				while (!cancel.get()) {
					AudioTrack at = track;
					if (at == null) { sleep(5); continue; }
					if (paused) { sleep(20); continue; }
					long total = store.total();
					if (readCursor >= total) {
						if (decodeDone) {
							// PCM 已全部喂完，等待硬件排空后回调完成
							try { at.stop(); } catch (Throwable t) {}
							playing = false;
							try { if (listener != null) listener.onCompletion(); } catch (Throwable t) {}
							break;
						}
						sleep(10); // 缓冲暂时空，等解码线程追上
						continue;
					}
					int n = store.read(readCursor, buf, buf.length);
					if (n <= 0) { sleep(5); continue; }
					int gen = seekGen;
					int written;
					try { written = at.write(buf, 0, n); }
					catch (Throwable t) { sleep(10); continue; }
					if (written <= 0) { sleep(5); continue; }
					// seek 期间的写入属于旧位置，丢弃其游标累加
					if (gen == seekGen) readCursor += written;
				}
			}
		}, "kathy-pcm-play");

		decodeThread.start();
		playThread.start();
	}

	private void createTrack(int sr, int ch) {
		try {
			int chCfg = ch >= 2 ? AudioFormat.CHANNEL_OUT_STEREO : AudioFormat.CHANNEL_OUT_MONO;
			int min = AudioTrack.getMinBufferSize(sr, chCfg, AudioFormat.ENCODING_PCM_16BIT);
			if (min <= 0) min = sr * ch * 2 / 4;
			int buf = Math.max(min * 2, sr * ch * 2 / 4); // 约 250ms
			AudioTrack at = new AudioTrack(AudioManager.STREAM_MUSIC, sr, chCfg,
					AudioFormat.ENCODING_PCM_16BIT, buf, AudioTrack.MODE_STREAM);
			at.setPlaybackRate((int) (sr * rate));
			if (!paused) at.play();
			track = at;
			playing = !paused;
		} catch (Throwable t) {
			lastErr = "atrack_err:" + t.getMessage();
			try { if (listener != null) listener.onError(lastErr); } catch (Throwable tt) {}
		}
	}

	/** 即时跳转：搬读游标 + flush 已排队数据 */
	public void seekTo(long ms) {
		if (!started) return;
		long target = Math.max(0, ms);
		if (durationMs > 0 && target > durationMs) target = durationMs;
		readCursor = target * sampleRate / 1000L * channels;
		seekGen++;
		AudioTrack at = track;
		if (at != null) { try { at.flush(); } catch (Throwable t) {} }
	}

	public void pause() {
		paused = true;
		playing = false;
		AudioTrack at = track;
		if (at != null) { try { if (at.getPlayState() == AudioTrack.PLAYSTATE_PLAYING) at.pause(); } catch (Throwable t) {} }
	}

	public void resume() {
		paused = false;
		AudioTrack at = track;
		if (at != null) { try { if (at.getPlayState() != AudioTrack.PLAYSTATE_PLAYING) at.play(); } catch (Throwable t) {} }
		playing = true;
	}

	public void setRate(float r) {
		rate = r > 0 ? r : 1f;
		AudioTrack at = track;
		if (at != null) { try { at.setPlaybackRate((int) (sampleRate * rate)); } catch (Throwable t) {} }
	}

	public boolean isPlaying() { return playing && !paused; }
	public boolean isActive() { return started && !cancel.get(); }
	public long positionMs() { return readCursor * 1000L / Math.max(1, sampleRate * channels); }
	public long durationMs() { return durationMs; }
	public String error() { return lastErr; }
	public boolean decodeDone() { return decodeDone; }

	/** 立即停止：取消解码/播放线程、释放 AudioTrack、清空 PCM 缓冲 */
	public void stop() {
		cancel.set(true);
		paused = false;
		playing = false;
		AudioTrack at = track;
		track = null;
		if (at != null) {
			try { at.stop(); } catch (Throwable t) {}
			try { at.release(); } catch (Throwable t) {}
		}
		if (wav != null) { wav.abort(); wav = null; }
		store.clear();
		if (decodeThread != null) decodeThread.interrupt();
		if (playThread != null) playThread.interrupt();
	}

	private static void sleep(long ms) {
		try { Thread.sleep(ms); } catch (InterruptedException e) {}
	}

	/** 把当前线程提权到音频优先级，尽量拉满大核频率、避免被丢到小核 */
	private static void boostSelf() {
		try { Process.setThreadPriority(Process.THREAD_PRIORITY_AUDIO); } catch (Throwable t) {}
	}

	private static long readDuration(String path) {
		android.media.MediaMetadataRetriever mmr = null;
		try {
			mmr = new MediaMetadataRetriever();
			mmr.setDataSource(path);
			String d = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION);
			if (d != null) return Long.parseLong(d);
		} catch (Throwable t) {} finally {
			if (mmr != null) { try { mmr.release(); } catch (Throwable t) {} }
		}
		return 0;
	}

	/** 线程安全的分块 PCM 存储：append 与 read 可并发，读范围受 total 限制 */
	private static final class PcmStore {
		private final ArrayList<short[]> blocks = new ArrayList<short[]>();
		private short[] cur;
		private int curLen = 0;
		private long total = 0;

		synchronized void append(short[] pcm, int len) {
			int off = 0;
			while (off < len) {
				if (cur == null) { cur = new short[BLOCK_SAMPLES]; curLen = 0; blocks.add(cur); }
				int space = BLOCK_SAMPLES - curLen;
				int n = Math.min(space, len - off);
				System.arraycopy(pcm, off, cur, curLen, n);
				curLen += n; off += n; total += n;
				if (curLen == BLOCK_SAMPLES) { cur = null; curLen = 0; }
			}
		}

		synchronized long total() { return total; }

		synchronized int read(long pos, short[] dst, int max) {
			if (pos < 0 || pos >= total) return 0;
			int want = (int) Math.min(max, total - pos);
			int done = 0;
			int bi = (int) (pos / BLOCK_SAMPLES);
			int in = (int) (pos % BLOCK_SAMPLES);
			while (done < want && bi < blocks.size()) {
				short[] b = blocks.get(bi);
				int n = Math.min(want - done, b.length - in);
				System.arraycopy(b, in, dst, done, n);
				done += n; in = 0; bi++;
			}
			return done;
		}

		synchronized void clear() { blocks.clear(); cur = null; curLen = 0; total = 0; }
	}
}

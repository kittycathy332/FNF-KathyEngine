package com.kathyengine.mobile;

import android.media.MediaCodec;
import android.media.MediaExtractor;
import android.media.MediaFormat;

import java.io.File;
import java.io.RandomAccessFile;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.ShortBuffer;
import java.util.Arrays;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * 流式混音：边解码 Inst/Vocal，边把叠加后的 PCM 通过回调吐出。
 * 调用方拿到 PCM 块后同时写 WAV 缓存 + 送 AudioTrack 播放，
 * 实现"边解码边出声"，不必等整首混完。
 *
 * 两轨按"已解码样本数"对齐：各解码器独立产出 PCM，累加进各自的短缓冲，
 * 凑够一块就配对叠加。若某轨先结束，剩余部分用另一轨单独输出（无人声段）。
 */
public final class StreamingMixer {
	/** 每次回调的采样点数（声道交错）。4096 ≈ 93ms@44.1kHz，兼顾延迟与效率 */
	private static final int CHUNK_SAMPLES = 4096;

	public interface PcmSink {
		/** 音频格式确定时回调一次 */
		void onFormat(int sampleRate, int channels);
		/** 一块 PCM（交错声道）。返回 false 表示中止 */
		boolean onChunk(short[] pcm, int len);
	}

	/**
	 * 流式混音。返回是否完整完成（false=取消或失败）。
	 * @param cancel 取消标志，为 true 时尽快停止
	 */
	public static boolean stream(String instPath, String vocalPath, PcmSink sink, AtomicBoolean cancel) {
		Decoder instDec = null, vocalDec = null;
		try {
			instDec = new Decoder(instPath);
			if (!instDec.valid()) { instDec.close(); return false; }
			if (vocalPath != null && new File(vocalPath).exists()) {
				vocalDec = new Decoder(vocalPath);
				if (!vocalDec.valid()) { vocalDec.close(); vocalDec = null; }
			}
			int sampleRate = instDec.sampleRate;
			int channels = instDec.channels;
			sink.onFormat(sampleRate, channels);

			// 各轨的样本缓冲（交错）。用动态数组累积，凑够 CHUNK 就吐出
			ChunkBuffer ib = new ChunkBuffer();
			ChunkBuffer vb = new ChunkBuffer();
			boolean instEos = false, vocalEos = (vocalDec == null);
			final int GUARD = 200; // 防止死循环

			while (!cancel.get() && !(instEos && vocalEos)) {
				int progress = 0;
				// 推进伴奏解码
				if (!instEos) {
					short[] out = instDec.pump(CHUNK_SAMPLES);
					if (out != null) ib.push(out);
					else instEos = instDec.eos();
					progress++;
				}
				// 推进人声解码
				if (!vocalEos) {
					short[] out = vocalDec.pump(CHUNK_SAMPLES);
					if (out != null) vb.push(out);
					else vocalEos = vocalDec.eos();
					progress++;
				}

				// 配对输出：两轨都有足够样本就叠加；某轨 EOS 则用另一轨
				boolean emitted = false;
				while (true) {
					int availI = ib.size();
					int availV = vb.size();
					int take = 0;
					if (!instEos && !vocalEos) take = Math.min(availI, availV);
					else if (!instEos) take = availI;
					else if (!vocalEos) take = availV;
					else take = Math.max(availI, availV);

					if (take >= CHUNK_SAMPLES) {
						short[] mix = new short[CHUNK_SAMPLES];
						short[] di = ib.pop(CHUNK_SAMPLES);
						short[] dv = (vocalDec != null) ? vb.pop(CHUNK_SAMPLES) : null;
						for (int i = 0; i < CHUNK_SAMPLES; i++) {
							int v;
							if (dv != null) v = (di[i] >> 1) + (dv[i] >> 1); // 双轨各减半，避免削波
							else v = di[i];
							mix[i] = (short) Math.max(-32768, Math.min(32767, v));
						}
						if (!sink.onChunk(mix, CHUNK_SAMPLES)) return false;
						emitted = true;
					} else {
						break;
					}
				}
				// 收尾：两轨都 EOS 后，把残余样本吐出
				if (instEos && vocalEos) {
					int rest = Math.max(ib.size(), vb.size());
					while (rest > 0) {
						int n = Math.min(CHUNK_SAMPLES, rest);
						short[] di = ib.pop(n);
						short[] dv = (vocalDec != null) ? vb.pop(n) : null;
						short[] mix = new short[n];
						for (int i = 0; i < n; i++) {
							int v;
							boolean both = dv != null && i < dv.length && i < di.length;
							if (both) v = (di[i] >> 1) + (dv[i] >> 1); // 双轨各减半，避免削波
							else v = (i < di.length ? di[i] : ((dv != null && i < dv.length) ? dv[i] : 0));
							mix[i] = (short) Math.max(-32768, Math.min(32767, v));
						}
						if (!sink.onChunk(mix, n)) return false;
						rest -= n;
					}
					break;
				}
				if (progress == 0 && !emitted) {
					// 两轨都在等待输出且无进展，让出 CPU
					try { Thread.sleep(1); } catch (InterruptedException e) { return false; }
				}
			}
			return !cancel.get();
		} catch (Throwable t) {
			return false;
		} finally {
			if (instDec != null) instDec.close();
			if (vocalDec != null) vocalDec.close();
		}
	}

	/** 单个音频解码器：每次 pump 尝试产出至多 wantSamples 个采样点 */
	private static final class Decoder {
		final MediaExtractor ex;
		final MediaCodec codec;
		int sampleRate = 44100, channels = 2;
		private final ByteBuffer[] inBufs, outBufs;
		private final MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
		private boolean inputEos = false, outputEos = false;

		Decoder(String path) throws Exception {
			ex = new MediaExtractor();
			ex.setDataSource(path);
			int track = -1;
			for (int i = 0; i < ex.getTrackCount(); i++) {
				MediaFormat f = ex.getTrackFormat(i);
				String mime = f.getString(MediaFormat.KEY_MIME);
				if (mime != null && mime.startsWith("audio/")) { track = i; break; }
			}
			if (track < 0) throw new Exception("no audio track");
			MediaFormat fmt = ex.getTrackFormat(track);
			if (fmt.containsKey(MediaFormat.KEY_SAMPLE_RATE)) sampleRate = fmt.getInteger(MediaFormat.KEY_SAMPLE_RATE);
			if (fmt.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) channels = fmt.getInteger(MediaFormat.KEY_CHANNEL_COUNT);
			String mime = fmt.getString(MediaFormat.KEY_MIME);
			ex.selectTrack(track);
			codec = MediaCodec.createDecoderByType(mime);
			codec.configure(fmt, null, null, 0);
			codec.start();
			inBufs = codec.getInputBuffers();
			outBufs = codec.getOutputBuffers();
		}

		boolean valid() { return codec != null; }
		boolean eos() { return outputEos; }

		/**
		 * 批量产 PCM：一次调用尽量把输入队列喂满、并把输出攒够 wantSamples 再返回。
		 * 旧版每次只喂一帧/取一帧、超时 0，主循环要空转几十轮才凑够一个 CHUNK，
		 * JNI dequeue 调用和 short[] 分配开销巨大，编码追不上播放。批量后吞吐显著提升。
		 */
		short[] pump(int wantSamples) {
			if (outputEos) return null;
			// 1) 批量喂输入：能塞多少塞多少（非阻塞）
			if (!inputEos) {
				while (true) {
					int idx = codec.dequeueInputBuffer(0);
					if (idx < 0) break; // 输入队列满，等下一轮
					ByteBuffer b = inBufs[idx];
					b.clear();
					int n = ex.readSampleData(b, 0);
					if (n < 0) {
						codec.queueInputBuffer(idx, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM);
						inputEos = true;
						break;
					} else {
						codec.queueInputBuffer(idx, 0, n, ex.getSampleTime(), 0);
						ex.advance();
					}
				}
			}
			// 2) 批量取输出：攒够 wantSamples 或没有更多可用为止
			short[] acc = new short[wantSamples * 2];
			int accLen = 0;
			while (accLen < wantSamples) {
				int idx = codec.dequeueOutputBuffer(info, 0);
				if (idx == MediaCodec.INFO_OUTPUT_BUFFERS_CHANGED) continue;
				if (idx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
					MediaFormat of = codec.getOutputFormat();
					if (of.containsKey(MediaFormat.KEY_SAMPLE_RATE)) sampleRate = of.getInteger(MediaFormat.KEY_SAMPLE_RATE);
					if (of.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) channels = of.getInteger(MediaFormat.KEY_CHANNEL_COUNT);
					continue;
				}
				if (idx < 0) break; // TRY_AGAIN_LATER：解码器暂无输出
				boolean eos = (info.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0;
				if (info.size > 0) {
					ByteBuffer ob = codec.getOutputBuffer(idx).order(ByteOrder.LITTLE_ENDIAN);
					ob.position(info.offset);
					ob.limit(info.offset + info.size);
					int n = info.size / 2;
					if (accLen + n > acc.length) acc = Arrays.copyOf(acc, accLen + n);
					ShortBuffer sb = ob.asShortBuffer();
					sb.get(acc, accLen, n);
					accLen += n;
				}
				codec.releaseOutputBuffer(idx, false);
				if (eos) { outputEos = true; break; }
			}
			if (accLen <= 0) return null;
			return accLen == acc.length ? acc : Arrays.copyOf(acc, accLen);
		}

		void close() {
			try { if (codec != null) { codec.stop(); codec.release(); } } catch (Throwable t) {}
			try { if (ex != null) ex.release(); } catch (Throwable t) {}
		}
	}

	/** 可 pop 的短数组缓冲 */
	private static final class ChunkBuffer {
		private short[] data = new short[CHUNK_SAMPLES * 4];
		private int len = 0;
		int size() { return len; }
		void push(short[] s) {
			ensure(len + s.length);
			System.arraycopy(s, 0, data, len, s.length);
			len += s.length;
		}
		short[] pop(int n) {
			if (n > len) n = len;
			short[] r = new short[n];
			System.arraycopy(data, 0, r, 0, n);
			System.arraycopy(data, n, data, 0, len - n);
			len -= n;
			return r;
		}
		private void ensure(int need) {
			if (need <= data.length) return;
			int cap = data.length;
			while (cap < need) cap *= 2;
			short[] n = new short[cap];
			System.arraycopy(data, 0, n, 0, len);
			data = n;
		}
	}

	/** WAV 写入辅助：先写头，边写数据，最后回填大小 */
	public static final class WavWriter {
		private final RandomAccessFile raf;
		private final int channels;
		private final int sampleRate;
		private final File outFile;
		private long dataLen = 0;
		// 写缓冲：攒够 64KB 再落盘，避免每个 4096-sample chunk 都触发一次
		// ByteBuffer 分配 + 系统调用，阻塞解码线程导致编码追不上播放。
		private final byte[] buf = new byte[64 * 1024];
		private int bufLen = 0;

		public WavWriter(String path, int sampleRate, int channels) throws Exception {
			this.channels = channels;
			this.sampleRate = sampleRate;
			File f = new File(path);
			this.outFile = f;
			File parent = f.getParentFile();
			if (parent != null) parent.mkdirs();
			raf = new RandomAccessFile(f, "rw");
			raf.setLength(0);
			raf.write(new byte[44]); // 占位
		}

		public void write(short[] pcm, int len) throws Exception {
			int off = 0;
			while (off < len) {
				int room = buf.length - bufLen;
				int n = Math.min(room, (len - off) * 2);
				// 按 short 边界转换（n 必为偶数，因为 room 与 (len-off)*2 都是偶数）
				for (int i = 0; i < n; i += 2) {
					short s = pcm[off + i / 2];
					buf[bufLen + i] = (byte) s;
					buf[bufLen + i + 1] = (byte) (s >> 8);
				}
				bufLen += n;
				off += n / 2;
				if (bufLen >= buf.length) flushBuf();
			}
			dataLen += len * 2;
		}

		private void flushBuf() throws Exception {
			if (bufLen > 0) { raf.write(buf, 0, bufLen); bufLen = 0; }
		}

	public void finish() {
		try {
				flushBuf();
				raf.seek(0);
				byte[] h = new byte[44];
				putAscii(h, 0, "RIFF");
				putInt(h, 4, 36 + (int) dataLen);
				putAscii(h, 8, "WAVE");
				putAscii(h, 12, "fmt ");
				putInt(h, 16, 16);
				putShort(h, 20, 1);
				putShort(h, 22, channels);
				putInt(h, 24, sampleRate);
				putInt(h, 28, sampleRate * channels * 2);
				putShort(h, 32, channels * 2);
				putShort(h, 34, 16);
				putAscii(h, 36, "data");
				putInt(h, 40, (int) dataLen);
				raf.write(h);
			} catch (Throwable t) {}
			finally { try { raf.close(); } catch (Throwable t) {} }
		}
		/** 中止：关闭并删除半截文件，避免被当成有效缓存命中 */
		public void abort() {
			try { raf.close(); } catch (Throwable t) {}
			try { if (outFile != null && outFile.exists()) outFile.delete(); } catch (Throwable t) {}
		}

		private static void putAscii(byte[] b, int o, String s) { for (int i = 0; i < s.length(); i++) b[o + i] = (byte) s.charAt(i); }
		private static void putInt(byte[] b, int o, int v) { b[o]=(byte)v; b[o+1]=(byte)(v>>8); b[o+2]=(byte)(v>>16); b[o+3]=(byte)(v>>24); }
		private static void putShort(byte[] b, int o, int v) { b[o]=(byte)v; b[o+1]=(byte)(v>>8); }
	}
}

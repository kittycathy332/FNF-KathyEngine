package com.kathyengine.mobile;

import android.media.MediaCodec;
import android.media.MediaExtractor;
import android.media.MediaFormat;

import java.io.File;
import java.io.FileOutputStream;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.ShortBuffer;
import java.util.ArrayList;
import java.util.List;

/**
 * 把两路 ogg 解码为 PCM16 并按采样点叠加，写成 WAV。纯 Android 系统 API。
 *
 * 性能要点：
 * - 两轨并行解码（各一线程）；
 * - 解码 buffer 超时用短值循环重试，不用长超时（长超时会累积成几十秒卡顿）。
 */
public final class AudioMixer {
	private static final long DEQ_TIMEOUT_US = 200000L; // 200ms 超时后循环重试

	private static final class Decoded {
		short[] pcm;
		int sampleRate, channels;
	}
	private static final class DecodeTask implements Runnable {
		final String path;
		volatile Decoded result;
		DecodeTask(String p) { path = p; }
		@Override public void run() { result = decode(path); }
	}

	/** 混音并写 WAV；两轨并行解码。返回是否成功 */
	public static boolean mix(String instPath, String vocalPath, String outWav) {
		DecodeTask ta = new DecodeTask(instPath);
		DecodeTask tb = (vocalPath != null && new File(vocalPath).exists()) ? new DecodeTask(vocalPath) : null;
		Thread threadA = new Thread(ta, "kathy-dec-inst");
		Thread threadB = tb != null ? new Thread(tb, "kathy-dec-vocal") : null;
		threadA.start();
		if (threadB != null) threadB.start();
		try { threadA.join(); } catch (Throwable t) {}
		if (threadB != null) { try { threadB.join(); } catch (Throwable t) {} }

		Decoded a = ta.result;
		if (a == null || a.pcm == null || a.pcm.length == 0) return false;
		Decoded b = tb != null ? tb.result : null;

		int sampleRate = a.sampleRate;
		int channels = a.channels;
		int len = a.pcm.length;
		if (b != null && b.pcm != null && b.pcm.length < len) len = b.pcm.length;

		File out = new File(outWav);
		File parent = out.getParentFile();
		if (parent != null) parent.mkdirs();
		FileOutputStream fos = null;
		try {
			fos = new FileOutputStream(out);
			byte[] pcmBytes = new byte[len * 2];
			for (int i = 0; i < len; i++) {
				int v = a.pcm[i];
				if (b != null && b.pcm != null) v += b.pcm[i];
				if (v > 32767) v = 32767;
				else if (v < -32768) v = -32768;
				pcmBytes[i * 2] = (byte) v;
				pcmBytes[i * 2 + 1] = (byte) (v >> 8);
			}
			writeWavHeader(fos, len * 2, sampleRate, channels);
			fos.write(pcmBytes);
			fos.flush();
			return true;
		} catch (Throwable t) {
			try { if (out.exists()) out.delete(); } catch (Throwable ignore) {}
			return false;
		} finally {
			try { if (fos != null) fos.close(); } catch (Throwable t) {}
		}
	}

	private static Decoded decode(String path) {
		MediaExtractor ex = new MediaExtractor();
		MediaCodec codec = null;
		try {
			ex.setDataSource(path);
			int track = -1;
			for (int i = 0; i < ex.getTrackCount(); i++) {
				MediaFormat fmt = ex.getTrackFormat(i);
				String mime = fmt.getString(MediaFormat.KEY_MIME);
				if (mime != null && mime.startsWith("audio/")) { track = i; break; }
			}
			if (track < 0) return null;
			MediaFormat fmt = ex.getTrackFormat(track);
			Decoded d = new Decoded();
			d.sampleRate = fmt.containsKey(MediaFormat.KEY_SAMPLE_RATE) ? fmt.getInteger(MediaFormat.KEY_SAMPLE_RATE) : 44100;
			d.channels = fmt.containsKey(MediaFormat.KEY_CHANNEL_COUNT) ? fmt.getInteger(MediaFormat.KEY_CHANNEL_COUNT) : 2;
			String mime = fmt.getString(MediaFormat.KEY_MIME);
			ex.selectTrack(track);

			codec = MediaCodec.createDecoderByType(mime);
			codec.configure(fmt, null, null, 0);
			codec.start();

			List<short[]> chunks = new ArrayList<short[]>();
			long totalSamples = 0;
			boolean inputEos = false, outputEos = false;
			MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();

			while (!outputEos) {
				if (!inputEos) {
					int inIdx = codec.dequeueInputBuffer(DEQ_TIMEOUT_US);
					if (inIdx >= 0) {
						ByteBuffer buf = codec.getInputBuffer(inIdx);
						buf.clear();
						int n = ex.readSampleData(buf, 0);
						if (n < 0) {
							codec.queueInputBuffer(inIdx, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM);
							inputEos = true;
						} else {
							codec.queueInputBuffer(inIdx, 0, n, ex.getSampleTime(), 0);
							ex.advance();
						}
					}
				}
				int outIdx = codec.dequeueOutputBuffer(info, DEQ_TIMEOUT_US);
				if (outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
					MediaFormat of = codec.getOutputFormat();
					if (of.containsKey(MediaFormat.KEY_SAMPLE_RATE)) d.sampleRate = of.getInteger(MediaFormat.KEY_SAMPLE_RATE);
					if (of.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) d.channels = of.getInteger(MediaFormat.KEY_CHANNEL_COUNT);
				} else if (outIdx >= 0) {
					if ((info.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
						outputEos = true;
					} else if (info.size > 0) {
						ByteBuffer ob = codec.getOutputBuffer(outIdx).order(ByteOrder.LITTLE_ENDIAN);
						ob.position(info.offset);
						ob.limit(info.offset + info.size);
						ShortBuffer sb = ob.asShortBuffer();
						short[] pcm = new short[info.size / 2];
						sb.get(pcm);
						chunks.add(pcm);
						totalSamples += pcm.length;
					}
					codec.releaseOutputBuffer(outIdx, false);
				}
			}

			d.pcm = new short[(int) totalSamples];
			int pos = 0;
			for (short[] c : chunks) { System.arraycopy(c, 0, d.pcm, pos, c.length); pos += c.length; }
			return d;
		} catch (Throwable t) {
			return null;
		} finally {
			try { if (codec != null) { codec.stop(); codec.release(); } } catch (Throwable t) {}
			try { ex.release(); } catch (Throwable t) {}
		}
	}

	private static void writeWavHeader(FileOutputStream fos, int pcmDataLen, int sampleRate, int channels) throws Exception {
		int byteRate = sampleRate * channels * 2;
		int blockAlign = channels * 2;
		byte[] h = new byte[44];
		putAscii(h, 0, "RIFF");
		putInt(h, 4, 36 + pcmDataLen);
		putAscii(h, 8, "WAVE");
		putAscii(h, 12, "fmt ");
		putInt(h, 16, 16);
		putShort(h, 20, 1);
		putShort(h, 22, channels);
		putInt(h, 24, sampleRate);
		putInt(h, 28, byteRate);
		putShort(h, 32, blockAlign);
		putShort(h, 34, 16);
		putAscii(h, 36, "data");
		putInt(h, 40, pcmDataLen);
		fos.write(h);
	}
	private static void putAscii(byte[] b, int o, String s) { for (int i = 0; i < s.length(); i++) b[o + i] = (byte) s.charAt(i); }
	private static void putInt(byte[] b, int o, int v) { b[o]=(byte)v; b[o+1]=(byte)(v>>8); b[o+2]=(byte)(v>>16); b[o+3]=(byte)(v>>24); }
	private static void putShort(byte[] b, int o, int v) { b[o]=(byte)v; b[o+1]=(byte)(v>>8); }
}

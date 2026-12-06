package com.wqar.quran_mem_helper

import android.annotation.SuppressLint
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import android.os.Process
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Low-latency 16 kHz mono PCM16 AudioRecord capture feeding directly into the
 * C++ SPSC ring buffer via JNI DirectByteBuffer (zero GC allocations per chunk).
 */
class AudioCapture {
  companion object {
    init {
      System.loadLibrary("tilawa_engine")
    }

    private const val SAMPLE_RATE = 16000
    private const val CHUNK_SAMPLES = 320 // 20 ms
    private const val CHUNK_BYTES = CHUNK_SAMPLES * 2
  }

  private external fun nativePushPcm16(
    engineHandle: Long,
    directBuffer: ByteBuffer,
    sampleCount: Int,
  ): Int

  private val running = AtomicBoolean(false)
  private var thread: Thread? = null
  private var recorder: AudioRecord? = null

  @SuppressLint("MissingPermission")
  fun start(engineHandle: Long) {
    if (engineHandle == 0L) {
      throw IllegalArgumentException("Invalid native engine handle")
    }
    if (running.getAndSet(true)) return

    val minBuf = AudioRecord.getMinBufferSize(
      SAMPLE_RATE,
      AudioFormat.CHANNEL_IN_MONO,
      AudioFormat.ENCODING_PCM_16BIT,
    )
    val bufSize = maxOf(minBuf, CHUNK_BYTES * 8)

    var rec = createAudioRecord(MediaRecorder.AudioSource.VOICE_RECOGNITION, bufSize)
    if (rec == null) {
      rec = createAudioRecord(MediaRecorder.AudioSource.MIC, bufSize)
    }
    if (rec == null) {
      running.set(false)
      throw IllegalStateException("Failed to initialize AudioRecord")
    }

    recorder = rec
    val directBuf = ByteBuffer.allocateDirect(CHUNK_BYTES).order(ByteOrder.LITTLE_ENDIAN)

    val worker = Thread({
      Process.setThreadPriority(Process.THREAD_PRIORITY_AUDIO)
      try {
        rec.startRecording()
        while (running.get()) {
          directBuf.clear()
          val bytesRead = rec.read(directBuf, CHUNK_BYTES, AudioRecord.READ_BLOCKING)
          if (bytesRead <= 0) {
            if (!running.get()) break
            continue
          }
          nativePushPcm16(engineHandle, directBuf, bytesRead / 2)
        }
      } finally {
        try {
          if (rec.recordingState == AudioRecord.RECORDSTATE_RECORDING) {
            rec.stop()
          }
        } catch (_: Throwable) {
        }
        try {
          rec.release()
        } catch (_: Throwable) {
        }
      }
    }, "tilawa-audio")

    thread = worker
    worker.start()
  }

  fun stop() {
    if (!running.getAndSet(false)) return
    val rec = recorder
    recorder = null
    try {
      rec?.stop()
    } catch (_: Throwable) {
    }
    val t = thread
    thread = null
    if (t != null) {
      try {
        t.join(1500)
      } catch (_: InterruptedException) {
      }
    }
  }

  @SuppressLint("MissingPermission")
  private fun createAudioRecord(source: Int, bufSize: Int): AudioRecord? {
    return try {
      val r = AudioRecord(
        source,
        SAMPLE_RATE,
        AudioFormat.CHANNEL_IN_MONO,
        AudioFormat.ENCODING_PCM_16BIT,
        bufSize,
      )
      if (r.state == AudioRecord.STATE_INITIALIZED) {
        r
      } else {
        r.release()
        null
      }
    } catch (_: Throwable) {
      null
    }
  }
}

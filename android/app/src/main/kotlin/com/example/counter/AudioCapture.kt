package com.wqar.quran_mem_helper

import android.annotation.SuppressLint
import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.MediaRecorder
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.Process
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Low-latency 16 kHz mono PCM16 AudioRecord capture feeding directly into the
 * C++ SPSC ring buffer via JNI DirectByteBuffer (zero GC allocations per chunk).
 *
 * Requests Android audio focus while recording and invokes [onInterrupted] if
 * another app or incoming phone call takes audio focus away.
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
  private val mainHandler = Handler(Looper.getMainLooper())
  private var thread: Thread? = null
  private var recorder: AudioRecord? = null
  private var audioManager: AudioManager? = null
  private var focusRequest: AudioFocusRequest? = null
  private var focusListener: AudioManager.OnAudioFocusChangeListener? = null

  @SuppressLint("MissingPermission")
  fun start(
    context: Context,
    engineHandle: Long,
    onInterrupted: ((String) -> Unit)? = null,
  ) {
    if (engineHandle == 0L) {
      throw IllegalArgumentException("Invalid native engine handle")
    }
    if (running.getAndSet(true)) return

    requestFocus(context, onInterrupted)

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
      abandonFocus()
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
    if (!running.getAndSet(false)) {
      abandonFocus()
      return
    }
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
    abandonFocus()
  }

  private fun requestFocus(context: Context, onInterrupted: ((String) -> Unit)?) {
    val am = context.applicationContext.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
      ?: return
    audioManager = am

    val listener = AudioManager.OnAudioFocusChangeListener { change ->
      if (change == AudioManager.AUDIOFOCUS_LOSS ||
        change == AudioManager.AUDIOFOCUS_LOSS_TRANSIENT
      ) {
        if (running.get()) {
          stop()
          onInterrupted?.let { cb ->
            mainHandler.post { cb("audio_focus_lost") }
          }
        }
      }
    }
    focusListener = listener

    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
      val attrs = AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_ASSISTANT)
        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
        .build()
      val req = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
        .setAudioAttributes(attrs)
        .setOnAudioFocusChangeListener(listener, mainHandler)
        .build()
      focusRequest = req
      am.requestAudioFocus(req)
    } else {
      @Suppress("DEPRECATION")
      am.requestAudioFocus(
        listener,
        AudioManager.STREAM_MUSIC,
        AudioManager.AUDIOFOCUS_GAIN_TRANSIENT,
      )
    }
  }

  private fun abandonFocus() {
    val am = audioManager ?: return
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
      focusRequest?.let { am.abandonAudioFocusRequest(it) }
      focusRequest = null
    } else {
      @Suppress("DEPRECATION")
      focusListener?.let { am.abandonAudioFocus(it) }
    }
    focusListener = null
    audioManager = null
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

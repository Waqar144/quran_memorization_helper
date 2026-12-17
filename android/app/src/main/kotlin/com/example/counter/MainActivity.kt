package com.wqar.quran_mem_helper

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.DocumentsContract
import androidx.annotation.NonNull
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream

class MainActivity : FlutterActivity() {
  private val CHANNEL_NAME = "org.quran_rev_helper/backupDB"
  private val AUDIO_CHANNEL_NAME = "org.quran_rev_helper/tilawaAudio"
  private val WRITE_REQUEST_CODE = 101
  private val RECORD_AUDIO_REQUEST_CODE = 102
  private val SAVE_ZIP_REQUEST_CODE = 103
  private lateinit var result: MethodChannel.Result
  private lateinit var data: String
  private var pendingZipResult: MethodChannel.Result? = null
  private var pendingZipFilePath: String? = null
  private var pendingMicPermResult: MethodChannel.Result? = null
  private val audioCapture = AudioCapture()
  private val audioPlayback = AudioPlayback()

  override fun onDestroy() {
    audioCapture.stop()
    audioPlayback.stop()
    super.onDestroy()
  }

  override fun configureFlutterEngine(@NonNull flutterEngine: FlutterEngine) {
    super.configureFlutterEngine(flutterEngine)
    val audioChannel = MethodChannel(
      flutterEngine.dartExecutor.binaryMessenger,
      AUDIO_CHANNEL_NAME
    )
    audioChannel.setMethodCallHandler { call, callResult ->
      when (call.method) {
        "hasPermission" -> {
          val granted = ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.RECORD_AUDIO
          ) == PackageManager.PERMISSION_GRANTED
          callResult.success(granted)
        }
        "requestPermission" -> {
          val granted = ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.RECORD_AUDIO
          ) == PackageManager.PERMISSION_GRANTED
          if (granted) {
            callResult.success(true)
          } else {
            pendingMicPermResult = callResult
            ActivityCompat.requestPermissions(
              this,
              arrayOf(Manifest.permission.RECORD_AUDIO),
              RECORD_AUDIO_REQUEST_CODE
            )
          }
        }
        "startCapture" -> {
          try {
            val handle = (call.argument<Number>("engineHandle") ?: 0L).toLong()
            audioCapture.start(this, handle) { reason ->
              runOnUiThread {
                audioChannel.invokeMethod("onInterrupted", reason)
              }
            }
            callResult.success(null)
          } catch (e: Throwable) {
            callResult.error("AUDIO_START_ERROR", e.message ?: "$e", null)
          }
        }
        "stopCapture" -> {
          audioCapture.stop()
          callResult.success(null)
        }
        "playPcm16" -> {
          val bytes = call.argument<ByteArray>("pcm")
          if (bytes != null) {
            audioPlayback.play(bytes) {
              runOnUiThread {
                audioChannel.invokeMethod("onPlaybackComplete", null)
              }
            }
          }
          callResult.success(null)
        }
        "stopPlayback" -> {
          audioPlayback.stop()
          callResult.success(null)
        }
        else -> callResult.notImplemented()
      }
    }
    MethodChannel(
      flutterEngine.dartExecutor.binaryMessenger,
      CHANNEL_NAME
    ).setMethodCallHandler { call, callResult ->
      if (call.method == "backupDB") {
        val jsonData = call.argument<String?>("data")
        if (jsonData != null) {
          result = callResult
          data = jsonData
          backupDatabase()
        } else {
          callResult.error("ERROR", "No data provided", null)
        }
      } else if (call.method == "saveZipFile") {
        val filePath = call.argument<String?>("filePath")
        val fileName = call.argument<String?>("fileName") ?: "mistake_clips.zip"
        if (filePath != null) {
          pendingZipResult = callResult
          pendingZipFilePath = filePath
          saveZipDocument(fileName)
        } else {
          callResult.error("ERROR", "No filePath provided", null)
        }
      } else {
        callResult.notImplemented()
      }
    }
  }

  override fun onRequestPermissionsResult(
    requestCode: Int,
    permissions: Array<out String>,
    grantResults: IntArray
  ) {
    if (requestCode == RECORD_AUDIO_REQUEST_CODE) {
      val pending = pendingMicPermResult
      pendingMicPermResult = null
      val granted = grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED
      pending?.success(granted)
      return
    }
    super.onRequestPermissionsResult(requestCode, permissions, grantResults)
  }

  private fun backupDatabase() {
    val intent = Intent(Intent.ACTION_CREATE_DOCUMENT)
    intent.addCategory(Intent.CATEGORY_OPENABLE)
    intent.type = "application/json"
    intent.putExtra(Intent.EXTRA_TITLE, "quran_memorization_backup.json")
    startActivityForResult(intent, WRITE_REQUEST_CODE)
  }

  private fun saveZipDocument(fileName: String) {
    val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
      addCategory(Intent.CATEGORY_OPENABLE)
      type = "application/zip"
      putExtra(Intent.EXTRA_TITLE, fileName)
      if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
        putExtra(
          DocumentsContract.EXTRA_INITIAL_URI,
          Uri.parse("content://com.android.externalstorage.documents/document/primary:Download")
        )
      }
    }
    startActivityForResult(intent, SAVE_ZIP_REQUEST_CODE)
  }

  override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
    super.onActivityResult(requestCode, resultCode, data)
    if (requestCode == WRITE_REQUEST_CODE) {
      if (resultCode == Activity.RESULT_OK) {
        val uri = data?.data
        if (uri != null) {
          writeInFile(uri)
        } else {
          result.error("ERROR", "No uri", null)
        }
      } else {
        result.success("CANCELED")
      }
    } else if (requestCode == SAVE_ZIP_REQUEST_CODE) {
      val zipResult = pendingZipResult
      val srcPath = pendingZipFilePath
      pendingZipResult = null
      pendingZipFilePath = null
      if (zipResult == null) return
      if (resultCode == Activity.RESULT_OK) {
        val uri = data?.data
        if (uri != null && srcPath != null) {
          writeZipToUri(uri, srcPath, zipResult)
        } else {
          zipResult.error("ERROR", "No uri or source file", null)
        }
      } else {
        zipResult.success("CANCELED")
      }
    }
  }

  private fun writeZipToUri(uri: Uri, srcPath: String, zipResult: MethodChannel.Result) {
    try {
      val srcFile = File(srcPath)
      val out = contentResolver.openOutputStream(uri)
      if (out == null) {
        zipResult.error("ERROR", "Failed to open output stream", null)
        return
      }
      out.use { outputStream ->
        srcFile.inputStream().use { inputStream ->
          inputStream.copyTo(outputStream)
        }
      }
      zipResult.success("SUCCESS")
    } catch (e: Exception) {
      zipResult.error("ERROR", "Unable to write zip: $e", null)
    }
  }

  private fun writeInFile(uri: Uri) {
    try {
      val outputStream = contentResolver.openOutputStream(uri) as FileOutputStream?
      if (outputStream == null) {
        result.error("ERROR", "Failed to get output stream", null)
        return
      }
      outputStream.channel.truncate(0)
      outputStream.write(data.toByteArray())
      outputStream.close()
      result.success("SUCCESS")
    } catch (e: Exception) {
      result.error("ERROR", "Unable to write: $e", null)
    }
  }
}

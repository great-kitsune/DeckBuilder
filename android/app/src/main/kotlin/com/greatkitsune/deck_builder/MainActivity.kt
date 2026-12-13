package com.greatkitsune.deck_builder

import android.app.Activity
import android.content.Intent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    companion object {
        private const val BACKUP_CHANNEL = "com.greatkitsune.deck_builder/backup_file"
        private const val REQUEST_SAVE_BACKUP = 41021
    }

    private val ioExecutor = Executors.newSingleThreadExecutor()
    private var pendingSaveResult: MethodChannel.Result? = null
    private var pendingSourcePath: String? = null

    @Suppress("DEPRECATION")
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, BACKUP_CHANNEL)
            .setMethodCallHandler { call, result ->
                if (call.method != "saveFileFromPath") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                if (pendingSaveResult != null) {
                    result.error("BUSY", "이미 파일 저장 창이 열려 있습니다.", null)
                    return@setMethodCallHandler
                }
                val sourcePath = call.argument<String>("sourcePath")
                val fileName = call.argument<String>("fileName") ?: "backup.zip"
                val mimeType = call.argument<String>("mimeType") ?: "application/zip"
                if (sourcePath.isNullOrEmpty() || !File(sourcePath).isFile) {
                    result.error("INVALID_SOURCE", "저장할 백업 파일을 찾을 수 없습니다.", null)
                    return@setMethodCallHandler
                }
                pendingSaveResult = result
                pendingSourcePath = sourcePath
                val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                    addCategory(Intent.CATEGORY_OPENABLE)
                    type = mimeType
                    putExtra(Intent.EXTRA_TITLE, fileName)
                }
                try {
                    startActivityForResult(intent, REQUEST_SAVE_BACKUP)
                } catch (e: Exception) {
                    pendingSaveResult = null
                    pendingSourcePath = null
                    result.error("LAUNCH_FAILED", e.message, null)
                }
            }
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode != REQUEST_SAVE_BACKUP) {
            super.onActivityResult(requestCode, resultCode, data)
            return
        }
        val callback = pendingSaveResult
        val sourcePath = pendingSourcePath
        pendingSaveResult = null
        pendingSourcePath = null
        if (callback == null) return

        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null || sourcePath == null) {
            callback.success(false)
            return
        }

        ioExecutor.execute {
            try {
                val output = try {
                    contentResolver.openOutputStream(uri, "wt")
                } catch (_: Exception) {
                    contentResolver.openOutputStream(uri)
                } ?: throw IllegalStateException("선택한 위치에 쓸 수 없습니다.")
                output.use { outStream ->
                    FileInputStream(File(sourcePath)).use { inStream ->
                        inStream.copyTo(outStream, bufferSize = 64 * 1024)
                    }
                    outStream.flush()
                }
                runOnUiThread { callback.success(true) }
            } catch (e: Exception) {
                runOnUiThread { callback.error("SAVE_FAILED", e.message, null) }
            }
        }
    }

    override fun onDestroy() {
        pendingSaveResult = null
        pendingSourcePath = null
        ioExecutor.shutdown()
        super.onDestroy()
    }
}

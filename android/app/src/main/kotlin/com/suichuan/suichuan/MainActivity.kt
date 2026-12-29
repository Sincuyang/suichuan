package com.suichuan.suichuan

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.util.UUID
import java.util.concurrent.atomic.AtomicInteger

class MainActivity : FlutterActivity() {
    private var channel: MethodChannel? = null
    private var initialPayload: Map<String, Any?>? = null
    private var initialReady = false
    private var initialDelivered = false
    private var initialResult: MethodChannel.Result? = null
    private val captureGeneration = AtomicInteger(0)

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        registerFileCipher(flutterEngine.dartExecutor.binaryMessenger)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "suichuan/files")
            .setMethodCallHandler { call, result ->
                if (call.method != "copyFile") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                try {
                    val file = File(requireNotNull(call.arguments as? String))
                    require(file.isFile && file.canRead())
                    // Reuse open_filex's non-exported provider. Android grants
                    // the pasting app read access to this one content URI.
                    val uri = FileProvider.getUriForFile(
                        this, "$packageName.fileProvider.com.crazecoder.openfile", file,
                    )
                    requireNotNull(getSystemService(ClipboardManager::class.java))
                        .setPrimaryClip(ClipData.newUri(contentResolver, file.name, uri))
                    result.success(null)
                } catch (_: Exception) {
                    result.error("copy_failed", "无法复制文件", null)
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "suichuan/transfer").setMethodCallHandler { call, result ->
            when (call.method) {
                "protect" -> TransferService.update(
                    applicationContext,
                    call.argument<Int>("files") ?: 0,
                    call.argument<Int>("percent") ?: 0,
                    call.argument<Number>("listenMs")?.toLong() ?: 0L,
                ) { ok -> result.success(ok) }
                "notifications" -> {
                    if (Build.VERSION.SDK_INT >= 33 &&
                        checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                        requestPermissions(arrayOf(android.Manifest.permission.POST_NOTIFICATIONS), 1742)
                    }
                    result.success(null)
                }
                "minimize" -> result.success(moveTaskToBack(true))
                else -> result.notImplemented()
            }
        }
        val methodChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "suichuan/share",
        )
        channel = methodChannel
        methodChannel.setMethodCallHandler { call: MethodCall, result: MethodChannel.Result ->
            when (call.method) {
                "getInitialShared" -> {
                    if (initialDelivered) {
                        result.success(null)
                    } else if (initialReady) {
                        initialDelivered = true
                        result.success(initialPayload)
                    } else {
                        initialResult = result
                    }
                }
                else -> result.notImplemented()
            }
        }
        val folderChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "suichuan/folder",
        )
        folderChannel.setMethodCallHandler { call: MethodCall, result: MethodChannel.Result ->
            if (call.method == "stageDirectory") {
                val uri = call.argument<String>("uri")?.let(Uri::parse)
                if (uri == null) {
                    result.error("invalid_uri", "缺少文件夹地址", null)
                    return@setMethodCallHandler
                }
                Thread {
                    try {
                        val staged = stageDirectory(uri)
                        runOnUiThread { result.success(staged) }
                    } catch (error: Throwable) {
                        runOnUiThread {
                            result.error(
                                "stage_failed",
                                "无法读取所选文件夹：${error.message ?: "未知错误"}",
                                null,
                            )
                        }
                    }
                }.start()
            } else {
                result.notImplemented()
            }
        }
        captureIntent(intent, isInitial = true)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        TransferService.endSession()
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        captureIntent(intent, isInitial = false)
    }

    private fun captureIntent(intent: Intent?, isInitial: Boolean) {
        val action = intent?.action
        if (intent == null ||
            (action != Intent.ACTION_SEND && action != Intent.ACTION_SEND_MULTIPLE)
        ) {
            if (isInitial) markInitialReady(null)
            return
        }

        val generation = captureGeneration.incrementAndGet()
        val mimeType = intent.type
        val text = if (action == Intent.ACTION_SEND) {
            intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()
        } else {
            null
        }
        val uris = collectStreamUris(intent, action)

        if (uris.isEmpty()) {
            deliver(mapOf("text" to text, "files" to emptyList<Map<String, Any?>>()), isInitial)
            return
        }

        Thread {
            val files = uris.mapNotNull { copySharedUri(it, mimeType, generation) }
            if (generation != captureGeneration.get()) return@Thread
            runOnUiThread {
                if (generation != captureGeneration.get()) return@runOnUiThread
                deliver(
                    mapOf("text" to text, "files" to files),
                    isInitial,
                )
            }
        }.start()
    }

    private fun collectStreamUris(intent: Intent, action: String): List<Uri> {
        val uris = mutableListOf<Uri>()
        if (action == Intent.ACTION_SEND_MULTIPLE) {
            @Suppress("DEPRECATION")
            intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)?.let {
                uris.addAll(it)
            }
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)?.let {
                uris.add(it)
            }
        }
        if (uris.isEmpty() && intent.clipData != null) {
            val clip = intent.clipData!!
            for (index in 0 until clip.itemCount) {
                clip.getItemAt(index).uri?.let { uris.add(it) }
            }
        }
        return uris
    }

    private fun copySharedUri(
        uri: Uri,
        fallbackMimeType: String?,
        generation: Int,
    ): Map<String, Any?>? {
        return try {
            val resolver = contentResolver
            var displayName: String? = null
            resolver.query(
                uri,
                arrayOf(OpenableColumns.DISPLAY_NAME),
                null,
                null,
                null,
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val column = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (column >= 0) displayName = cursor.getString(column)
                }
            }
            val safeName = sanitizeName(displayName ?: "shared_${System.currentTimeMillis()}")
            val directory = File(cacheDir, "shared_inbox")
            if (!directory.exists()) directory.mkdirs()
            val destination = File(directory, "${UUID.randomUUID()}_$safeName")
            resolver.openInputStream(uri)?.use { input ->
                FileOutputStream(destination).use { output ->
                    val buffer = ByteArray(256 * 1024)
                    while (true) {
                        if (generation != captureGeneration.get()) {
                            destination.delete()
                            return null
                        }
                        val count = input.read(buffer)
                        if (count < 0) break
                        output.write(buffer, 0, count)
                    }
                    output.flush()
                }
            } ?: return null
            mapOf(
                "path" to destination.absolutePath,
                "name" to safeName,
                "mimeType" to (resolver.getType(uri) ?: fallbackMimeType ?: "application/octet-stream"),
            )
        } catch (_: Throwable) {
            null
        }
    }

    private fun sanitizeName(input: String): String {
        val cleaned = input
            .replace(Regex("[\\\\/:*?\"<>|\\u0000-\\u001F]"), "_")
            .trim()
            .trimEnd('.')
        return (if (cleaned.isEmpty()) "shared_file" else cleaned).take(120)
    }

    private fun stageDirectory(treeUri: Uri): Map<String, Any> {
        val rootDocumentId = DocumentsContract.getTreeDocumentId(treeUri)
        val rootUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, rootDocumentId)
        var rootName = "文件夹"
        contentResolver.query(
            rootUri,
            arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME),
            null,
            null,
            null,
        )?.use { cursor ->
            if (cursor.moveToFirst()) {
                val column = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
                if (column >= 0) {
                    cursor.getString(column)?.let { rootName = it }
                }
            }
        }
        val base = File(cacheDir, "folder_stage/${UUID.randomUUID()}")
        val destination = File(base, sanitizeName(rootName))
        if (!destination.mkdirs() && !destination.isDirectory) {
            throw IllegalStateException("无法创建临时目录")
        }
        copyDocumentTree(treeUri, rootDocumentId, destination)
        return mapOf(
            "path" to destination.absolutePath,
            "name" to rootName,
        )
    }

    private fun copyDocumentTree(treeUri: Uri, parentDocumentId: String, destination: File) {
        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(
            treeUri,
            parentDocumentId,
        )
        val projection = arrayOf(
            DocumentsContract.Document.COLUMN_DOCUMENT_ID,
            DocumentsContract.Document.COLUMN_DISPLAY_NAME,
            DocumentsContract.Document.COLUMN_MIME_TYPE,
        )
        contentResolver.query(childrenUri, projection, null, null, null)?.use { cursor ->
            val idColumn = cursor.getColumnIndexOrThrow(DocumentsContract.Document.COLUMN_DOCUMENT_ID)
            val nameColumn = cursor.getColumnIndexOrThrow(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
            val mimeColumn = cursor.getColumnIndexOrThrow(DocumentsContract.Document.COLUMN_MIME_TYPE)
            while (cursor.moveToNext()) {
                val documentId = cursor.getString(idColumn)
                val safeName = sanitizeName(cursor.getString(nameColumn) ?: "file")
                val mimeType = cursor.getString(mimeColumn)
                val target = uniqueChild(destination, safeName)
                if (mimeType == DocumentsContract.Document.MIME_TYPE_DIR) {
                    if (!target.mkdirs() && !target.isDirectory) {
                        throw IllegalStateException("无法创建子文件夹")
                    }
                    copyDocumentTree(treeUri, documentId, target)
                } else {
                    val documentUri = DocumentsContract.buildDocumentUriUsingTree(
                        treeUri,
                        documentId,
                    )
                    contentResolver.openInputStream(documentUri)?.use { input ->
                        FileOutputStream(target).use { output ->
                            val buffer = ByteArray(256 * 1024)
                            while (true) {
                                val count = input.read(buffer)
                                if (count < 0) break
                                output.write(buffer, 0, count)
                            }
                            output.flush()
                        }
                    } ?: throw IllegalStateException("无法读取文件 $safeName")
                }
            }
        }
    }

    private fun uniqueChild(directory: File, name: String): File {
        var candidate = File(directory, name)
        if (!candidate.exists()) return candidate
        val dot = name.lastIndexOf('.')
        val stem = if (dot > 0) name.substring(0, dot) else name
        val extension = if (dot > 0) name.substring(dot) else ""
        var counter = 1
        while (candidate.exists()) {
            candidate = File(directory, "$stem ($counter)$extension")
            counter++
        }
        return candidate
    }

    private fun deliver(payload: Map<String, Any?>, isInitial: Boolean) {
        if (isInitial) {
            markInitialReady(payload)
        } else {
            channel?.invokeMethod("onShared", payload)
        }
    }

    private fun markInitialReady(payload: Map<String, Any?>?) {
        initialPayload = payload
        initialReady = true
        val result = initialResult
        if (result != null) {
            initialResult = null
            initialDelivered = true
            result.success(payload)
        }
    }
}

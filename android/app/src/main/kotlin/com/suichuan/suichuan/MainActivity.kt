package com.suichuan.suichuan

import android.content.Intent
import android.net.Uri
import android.provider.OpenableColumns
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
        captureIntent(intent, isInitial = true)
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

package com.suichuan.suichuan

import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.security.GeneralSecurityException
import javax.crypto.BadPaddingException
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

// Use the platform provider on a serial background queue. Control messages,
// pairing and the wire format remain the responsibility of the Dart client.
internal fun registerFileCipher(messenger: BinaryMessenger) {
    MethodChannel(
        messenger, "suichuan/file-cipher", StandardMethodCodec.INSTANCE,
        messenger.makeBackgroundTaskQueue()
    ).setMethodCallHandler { call, result ->
        if (call.method != "gcm") {
            result.notImplemented()
            return@setMethodCallHandler
        }
        val key = call.argument<ByteArray>("key")
        val nonce = call.argument<ByteArray>("nonce")
        val data = call.argument<ByteArray>("data")
        val aad = call.argument<ByteArray>("aad")
        val tag = call.argument<ByteArray>("tag")
        if (key == null || key.size != 32 || nonce == null || nonce.size != 12 ||
            data == null || aad == null || (tag != null && tag.size != 16)) {
            result.error("parameters", "Invalid file cipher parameters", null)
            return@setMethodCallHandler
        }
        try {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(if (tag == null) Cipher.ENCRYPT_MODE else Cipher.DECRYPT_MODE,
                SecretKeySpec(key, "AES"), GCMParameterSpec(128, nonce))
            cipher.updateAAD(aad)
            result.success(cipher.doFinal(if (tag == null) data else data + tag))
        } catch (_: BadPaddingException) {
            result.error("authentication", "File block authentication failed", null)
        } catch (_: GeneralSecurityException) {
            result.error("unsupported", "Platform cipher unavailable", null)
        } finally {
            key.fill(0)
        }
    }
}

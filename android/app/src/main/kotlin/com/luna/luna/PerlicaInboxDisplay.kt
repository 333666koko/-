package com.luna.luna

import android.app.Activity
import android.util.AtomicFile
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.io.File
import java.io.FileOutputStream

/** Two local presentation preferences, never an archive, identity or credential. */
internal class PerlicaInboxDisplay(private val activity: Activity) {
    private var channel: MethodChannel? = null
    @Volatile private var owner = 0L

    fun configure(engine: FlutterEngine) {
        if (activity.packageName != "org.perlica.pocket" &&
            activity.packageName != "org.perlica.pocket.new") return
        val generation = ++owner
        val messenger = engine.dartExecutor.binaryMessenger
        channel?.setMethodCallHandler(null)
        channel = MethodChannel(messenger, "com.luna.luna/perlica_inbox_display",
            StandardMethodCodec.INSTANCE, messenger.makeBackgroundTaskQueue()).also { c ->
            c.setMethodCallHandler { call, result ->
                try {
                    val args = call.arguments as? Map<*, *> ?: error("arguments")
                    val answer = synchronized(lock) {
                        check(owner == generation)
                        val path = File(activity.noBackupFilesDir, "perlica_inbox_display_v1")
                        val file = AtomicFile(path)
                        when (call.method) {
                            "read" -> {
                                check(args.isEmpty())
                                val raw = if (!path.exists() && !File(path.path + ".bak").exists() &&
                                    !File(path.path + ".new").exists()) byteArrayOf(1, 0, 0)
                                    else file.openRead().use { it.readBoundedDisplay() }
                                check(raw.size == 3 && raw[0] == 1.toByte())
                                check(raw[1] in 0..1 && raw[2] in 0..1)
                                mapOf("pinned" to (raw[1] == 1.toByte()), "showActivity" to (raw[2] == 1.toByte()))
                            }
                            "write" -> {
                                check(args.keys == setOf("pinned", "showActivity"))
                                val pinned = args["pinned"] as? Boolean ?: error("pinned")
                                val activityShown = args["showActivity"] as? Boolean ?: error("showActivity")
                                val bytes = byteArrayOf(1, if (pinned) 1 else 0, if (activityShown) 1 else 0)
                                var pending: FileOutputStream? = null
                                try {
                                    pending = file.startWrite()
                                    pending.write(bytes)
                                    pending.fd.sync()
                                    file.finishWrite(pending)
                                    pending = null
                                } finally {
                                    if (pending != null) file.failWrite(pending)
                                }
                                check(file.openRead().use { it.readBoundedDisplay() }.contentEquals(bytes))
                                mapOf("ok" to true)
                            }
                            else -> null
                        }
                    }
                    if (answer == null) result.notImplemented() else result.success(answer)
                } catch (_: Exception) {
                    result.error("POCKET_DISPLAY_UNAVAILABLE", "Inbox display setting unavailable.", null)
                }
            }
        }
    }

    fun close() {
        owner++
        channel?.setMethodCallHandler(null)
        channel = null
    }

    private fun java.io.InputStream.readBoundedDisplay(): ByteArray {
        val out = ByteArray(4)
        var offset = 0
        while (offset < out.size) {
            val read = read(out, offset, out.size - offset)
            if (read < 0) break
            check(read > 0)
            offset += read
        }
        return out.copyOf(offset)
    }

    companion object {
        private val lock = Any()
    }
}

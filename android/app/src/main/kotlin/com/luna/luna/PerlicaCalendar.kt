package com.luna.luna

import android.content.ActivityNotFoundException
import android.content.Intent
import android.provider.CalendarContract
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** Hands one tightly validated focus-time draft to the system calendar editor. */
internal class PerlicaCalendar(private val activity: FlutterActivity) {
    companion object {
        private const val CHANNEL = "org.perlica.lunafull/calendar"
        private const val DRAFT_DEBOUNCE_MS = 1_500L
        private const val HALF_HOUR_MS = 30L * 60L * 1000L
        private const val WITHIN_MS = 24L * 60L * 60L * 1000L
    }

    private var channel: MethodChannel? = null
    private var lastBeginMs: Long? = null
    private var lastEndMs: Long? = null
    private var lastDraftAtMs = 0L

    fun configure(engine: FlutterEngine) {
        val methodChannel = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL)
        channel = methodChannel
        methodChannel.setMethodCallHandler { call, result ->
            if (call.method != "draft") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            result.success(
                try {
                    draft(call)
                } catch (_: Throwable) {
                    // Malformed platform data must be a harmless refusal.
                    false
                }
            )
        }
    }

    fun close() {
        channel?.setMethodCallHandler(null)
        channel = null
    }

    private fun draft(call: MethodCall): Boolean {
        // This channel is intentionally foreground-only. Both checks are
        // required: a resumed Activity can still have lost its visible window.
        val lifecycle = (activity as? LifecycleOwner)?.lifecycle ?: return false
        if (lifecycle.currentState != Lifecycle.State.RESUMED || !activity.hasWindowFocus()) return false
        val args = call.arguments as? Map<*, *> ?: return false
        if (args.size != 2 || !args.containsKey("beginMs") || !args.containsKey("endMs")) return false
        val begin = integerMillis(args["beginMs"]) ?: return false
        val end = integerMillis(args["endMs"]) ?: return false
        val now = System.currentTimeMillis()
        if (begin < now || end <= begin || end - begin != HALF_HOUR_MS ||
            begin > now + WITHIN_MS || end > now + WITHIN_MS) {
            return false
        }
        if (!isLocalHalfHour(begin) || !isLocalHalfHour(end)) return false
        val current = now
        if (begin == lastBeginMs && end == lastEndMs && current - lastDraftAtMs < DRAFT_DEBOUNCE_MS) {
            return false
        }

        val intent = Intent(Intent.ACTION_INSERT).apply {
            data = CalendarContract.Events.CONTENT_URI
            putExtra(CalendarContract.Events.TITLE, "专注时间")
            putExtra(CalendarContract.EXTRA_EVENT_BEGIN_TIME, begin)
            putExtra(CalendarContract.EXTRA_EVENT_END_TIME, end)
        }
        return try {
            activity.startActivity(intent)
            lastBeginMs = begin
            lastEndMs = end
            lastDraftAtMs = current
            true
        } catch (_: ActivityNotFoundException) {
            false
        } catch (_: SecurityException) {
            false
        } catch (_: Throwable) {
            // A missing/blocked calendar editor must never escape the channel.
            false
        }
    }

    private fun integerMillis(value: Any?): Long? = when (value) {
        is Int -> value.toLong()
        is Long -> value
        else -> null
    }

    /** Validate wall-clock half-hours, not UTC epoch divisibility (some zones
     * have offsets that are not a whole number of hours). */
    private fun isLocalHalfHour(epochMs: Long): Boolean {
        val calendar = java.util.Calendar.getInstance().apply { timeInMillis = epochMs }
        return calendar.get(java.util.Calendar.SECOND) == 0 &&
            calendar.get(java.util.Calendar.MILLISECOND) == 0 &&
            calendar.get(java.util.Calendar.MINUTE) % 30 == 0
    }
}

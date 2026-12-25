package com.luna.luna

import android.Manifest
import android.app.Activity
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.util.AtomicFile
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import com.luna.luna.PerlicaLocalReminderPolicy.Miss
import com.luna.luna.PerlicaLocalReminderPolicy.Phase
import com.luna.luna.PerlicaLocalReminderPolicy.Plan
import com.luna.luna.PerlicaLocalReminderPolicy.State
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.io.FileNotFoundException
import java.util.TimeZone
import java.util.UUID
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong

internal class PerlicaLocalReminder(private val activity: Activity) {
    private var channel: MethodChannel? = null
    @Volatile private var isResumed = false
    @Volatile private var closed = false
    private val foregroundGeneration = AtomicLong()

    fun configure(engine: FlutterEngine) {
        if (!supports(activity)) return
        channel?.setMethodCallHandler(null)
        val messenger = engine.dartExecutor.binaryMessenger
        channel = MethodChannel(messenger, CHANNEL, StandardMethodCodec.INSTANCE, messenger.makeBackgroundTaskQueue())
            .also { it.setMethodCallHandler(::handle) }
    }

    fun onResume() { foregroundGeneration.incrementAndGet(); isResumed = true }
    fun onPause() { isResumed = false; foregroundGeneration.incrementAndGet() }

    fun close() {
        isResumed = false
        foregroundGeneration.incrementAndGet()
        closed = true
        channel?.setMethodCallHandler(null)
        channel = null
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        if (call.method !in setOf("status", "arm", "disable", "dismiss")) return result.notImplemented()
        val context = activity.applicationContext
        try {
            val response = synchronized(lock) {
                if (closed || !supports(context)) fail("unsupported", "本机提醒不可用。")
                when (call.method) {
                    "status" -> {
                        noArguments(call)
                        expireLocked(context)
                    }
                    "arm" -> armLocked(context, call)
                    "disable" -> {
                        noArguments(call)
                        disableLocked(context)
                    }
                    else -> dismissLocked(context, call)
                }.let { wire(context, it) }
            }
            result.success(response)
        } catch (error: ReminderError) {
            result.error(error.code, error.message, null)
        } catch (_: Exception) {
            result.error("storage_error", "无法确认本机提醒状态。", null)
        }
    }

    private fun armLocked(context: Context, call: MethodCall): State {
        val args = exact(call, "delayHours", "template", "notify", "consent")
        val hours = args["delayHours"] as? Int ?: invalid()
        val template = (args["template"] as? String)?.let(PerlicaLocalReminderPolicy::template) ?: invalid()
        val notify = args["notify"] as? Boolean ?: invalid()
        if (args["consent"] != true || !PerlicaLocalReminderPolicy.allowsDelay(hours)) invalid()
        val approvedGeneration = foregroundGeneration.get()
        if (!isResumed) fail("unsupported", "只能在前台确认本机提醒。")

        val old = expireLocked(context)
        if (old.plan?.phase == Phase.ARMED || old.plan?.phase == Phase.DELIVERED) {
            fail("busy", "请先取消或移除当前提醒。")
        }
        val now = System.currentTimeMillis()
        val zone = TimeZone.getDefault()
        if (PerlicaLocalReminderPolicy.nextAllowedAt(old, now, zone) != null) {
            fail("rate_limited", "本机提醒每天最多一次，且任意两次至少相隔 24 小时。")
        }
        val dueAt = PerlicaLocalReminderPolicy.dueAt(now, hours, zone)
        val work = OneTimeWorkRequestBuilder<PerlicaLocalReminderWorker>()
            .setInitialDelay(dueAt - now, TimeUnit.MILLISECONDS)
            .build()
        val next = old.copy(plan = Plan(work.id.toString(), dueAt, template, notify))
        try {
            // A worker may run only with its matching durable generation. If killed between
            // enqueue and this commit, orphan work has no authority and produces nothing.
            WorkManager.getInstance(context).enqueueUniqueWork(WORK_NAME, ExistingWorkPolicy.REPLACE, work)
                .result.get(10, TimeUnit.SECONDS)
        } catch (error: Exception) {
            cancelWork(context, work.id)
            if (error is InterruptedException) Thread.currentThread().interrupt()
            fail("schedule_error", "Android 未确认安排本机提醒。")
        }
        try {
            if (closed || !isResumed || foregroundGeneration.get() != approvedGeneration) {
                fail("unsupported", "只能在前台确认本机提醒。")
            }
            writeState(context, next)
            revokedGeneration = null
        } catch (error: Exception) {
            cancelWork(context, work.id)
            throw error
        }
        return next
    }

    private fun disableLocked(context: Context): State {
        // Even if the journal is damaged, a withdrawal attempt should still clear
        // the isolated system notification. Never fabricate a fresh state on error.
        val notificationCleared = cancelNotification(context)
        val old = readState(context)
        val next = PerlicaLocalReminderPolicy.disable(old)
        if (old.plan?.phase == Phase.ARMED) revokedGeneration = old.plan.id
        try {
            if (old != next) writeState(context, next)
        } finally {
            // Cancellation is cleanup, not the authorization fence. Delayed work cannot
            // post after a successful disable, even if WorkManager cancellation lags.
            old.plan?.takeIf { it.phase == Phase.ARMED }
                ?.let { cancelWork(context, UUID.fromString(it.id)) }
        }
        if (!notificationCleared) fail("schedule_error", "本机提醒已停用，但系统通知未确认撤回。")
        return next
    }

    private fun dismissLocked(context: Context, call: MethodCall): State {
        val id = exact(call, "id")["id"] as? String ?: invalid()
        if (!PerlicaLocalReminderPolicy.isId(id)) invalid()
        val old = expireLocked(context)
        val next = PerlicaLocalReminderPolicy.dismiss(old, id)
        if (next != old) {
            if (!cancelNotification(context)) fail("schedule_error", "系统通知未确认撤回。")
            writeState(context, next)
        }
        return next
    }

    companion object {
        private val PACKAGES = setOf("org.perlica.pocket", "org.perlica.pocket.new")
        private const val CHANNEL = "com.luna.luna/perlica_local_reminder"
        private const val WORK_NAME = "perlica_local_reminder_v1"
        private const val FILE_NAME = "perlica_local_reminder_v1.bin"
        private const val FORMAT = 1
        private const val NOTIFICATION_CHANNEL = "perlica_local_reminder"
        private const val NOTIFICATION_TAG = "perlica_local_reminder"
        private const val NOTIFICATION_ID = 9317
        private const val NOTIFICATION_TIMEOUT_MS = 2 * 3_600_000L
        // The Activity and WorkManager run in the same Android app process. No remote
        // worker or other process may be added without replacing this synchronization.
        private val lock = Any()
        // Additional same-process fence while persistence/WM cancellation may
        // fail. The durable generation still decides after process death.
        private var revokedGeneration: String? = null

        fun supports(context: Context) = context.packageName in PACKAGES

        fun runDue(context: Context, id: UUID, interrupted: Boolean, isStopped: () -> Boolean) {
            if (!supports(context)) return
            synchronized(lock) {
                if (isStopped() || revokedGeneration == id.toString()) return
                val old = readState(context)
                val next = PerlicaLocalReminderPolicy.delivery(
                    old, id.toString(), System.currentTimeMillis(), TimeZone.getDefault(), interrupted,
                )
                if (next == old) return
                writeState(context, next)
                val plan = next.plan ?: return
                if (!plan.notify || plan.phase != Phase.DELIVERED || isStopped()) return
                // Recheck the committed generation and time/permission immediately before posting.
                // Posting and withdrawal take this very same lock; no deferred delivery callback.
                val committed = readState(context).plan
                if (committed != null && committed == plan && PerlicaLocalReminderPolicy.mayNotify(
                        committed, System.currentTimeMillis(), TimeZone.getDefault(),
                    ) && !isStopped()
                ) postNotification(context, committed, isStopped)
            }
        }

        private fun expireLocked(context: Context): State {
            val old = readState(context)
            val next = PerlicaLocalReminderPolicy.expire(old, System.currentTimeMillis())
            if (old != next) writeState(context, next)
            return next
        }

        private fun cancelWork(context: Context, id: UUID) {
            try { WorkManager.getInstance(context).cancelWorkById(id) } catch (_: Exception) { }
        }

        private fun atomic(context: Context) = AtomicFile(File(context.noBackupFilesDir, FILE_NAME))

        private fun readState(context: Context): State {
            val file = atomic(context)
            val stream = try {
                file.openRead()
            } catch (error: FileNotFoundException) {
                // A first-start .new without a committed file provides no authority.
                if (file.baseFile.exists() || File(file.baseFile.path + ".bak").exists()) throw error
                return State()
            }
            return stream.use { input ->
                check(input.channel.size() in 1L..512L)
                DataInputStream(input).let { data ->
                    check(data.readInt() == FORMAT)
                    val last = data.readLong()
                    val plan = if (readBoolean(data)) {
                        val id = data.readUTF()
                        val due = data.readLong()
                        val template = PerlicaLocalReminderPolicy.template(data.readUTF()) ?: error("template")
                        val notify = readBoolean(data)
                        val phase = data.readUTF().let { value -> Phase.values().first { it.wire == value } }
                        val reason = data.readUTF().takeIf(String::isNotEmpty)
                            ?.let { value -> Miss.values().first { it.wire == value } }
                        Plan(id, due, template, notify, phase, reason)
                    } else null
                    check(data.read() == -1)
                    State(last, plan)
                }
            }
        }

        private fun readBoolean(data: DataInputStream): Boolean = when (data.readUnsignedByte()) {
            0 -> false
            1 -> true
            else -> error("boolean")
        }

        private fun writeState(context: Context, state: State) {
            val bytes = ByteArrayOutputStream().apply {
                DataOutputStream(this).use { data ->
                    data.writeInt(FORMAT)
                    data.writeLong(state.lastDeliveredAtMs)
                    val plan = state.plan
                    data.writeBoolean(plan != null)
                    if (plan != null) {
                        data.writeUTF(plan.id)
                        data.writeLong(plan.dueAtMs)
                        data.writeUTF(plan.template.wire)
                        data.writeBoolean(plan.notify)
                        data.writeUTF(plan.phase.wire)
                        data.writeUTF(plan.reason?.wire.orEmpty())
                    }
                }
            }.toByteArray()
            val file = atomic(context)
            val output = file.startWrite()
            try {
                output.write(bytes)
                output.fd.sync()
                file.finishWrite(output)
            } catch (error: Exception) {
                file.failWrite(output)
                throw error
            }
            check(readState(context) == state)
        }

        private fun wire(context: Context, state: State): Map<String, Any?> {
            val plan = state.plan
            return mapOf(
                "schemaVersion" to FORMAT,
                "state" to (plan?.phase?.wire ?: "disabled"),
                "dueAtMs" to plan?.dueAtMs,
                "template" to plan?.template?.wire,
                "notify" to (plan?.notify ?: false),
                "item" to plan?.takeIf { it.phase == Phase.DELIVERED }?.let {
                    mapOf("id" to it.id, "template" to it.template.wire, "text" to it.template.text,
                        "deliveredAtMs" to state.lastDeliveredAtMs, "source" to "local_reminder")
                },
                "reason" to plan?.reason?.wire,
                "notificationAvailable" to notificationAvailable(context),
                "nextAllowedAtMs" to PerlicaLocalReminderPolicy.nextAllowedAt(
                    state, System.currentTimeMillis(), TimeZone.getDefault(),
                ),
            )
        }

        private fun notificationAvailable(context: Context): Boolean = try {
            val manager = context.getSystemService(NotificationManager::class.java)
            manager != null &&
                (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
                    ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) ==
                    PackageManager.PERMISSION_GRANTED) &&
                NotificationManagerCompat.from(context).areNotificationsEnabled() &&
                (Build.VERSION.SDK_INT < Build.VERSION_CODES.O ||
                    manager.getNotificationChannel(NOTIFICATION_CHANNEL)?.importance != NotificationManager.IMPORTANCE_NONE)
        } catch (_: Exception) { false }

        // Caller holds lock throughout; final checks sit immediately by the OS side effect.
        private fun postNotification(context: Context, committed: Plan, isStopped: () -> Boolean) {
            if (!notificationAvailable(context)) return
            try {
                val manager = context.getSystemService(NotificationManager::class.java) ?: return
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                    manager.getNotificationChannel(NOTIFICATION_CHANNEL) == null
                ) {
                    manager.createNotificationChannel(NotificationChannel(
                        NOTIFICATION_CHANNEL, "小佩本机提醒", NotificationManager.IMPORTANCE_LOW,
                    ).apply { setShowBadge(false) })
                }
                val launch = context.packageManager.getLaunchIntentForPackage(context.packageName)?.apply {
                    addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
                }
                val tap = launch?.let {
                    PendingIntent.getActivity(context, NOTIFICATION_ID, it, PendingIntent.FLAG_IMMUTABLE)
                }
                val notification = NotificationCompat.Builder(context, NOTIFICATION_CHANNEL)
                    .setSmallIcon(R.drawable.ic_luna_notification)
                    .setContentTitle("小佩 · 本机提醒")
                    .setContentText("打开应用查看本机提醒。")
                    .setVisibility(NotificationCompat.VISIBILITY_SECRET)
                    .setPriority(NotificationCompat.PRIORITY_LOW)
                    .setSilent(true)
                    .setOnlyAlertOnce(true)
                    .setTimeoutAfter(NOTIFICATION_TIMEOUT_MS)
                    .setAutoCancel(true)
                    .apply { if (tap != null) setContentIntent(tap) }
                    .build()
                if (notificationAvailable(context) && !isStopped() &&
                    PerlicaLocalReminderPolicy.mayNotify(committed, System.currentTimeMillis(), TimeZone.getDefault())
                ) manager.notify(NOTIFICATION_TAG, NOTIFICATION_ID, notification)
            } catch (_: Exception) {
                // Permission/system state may change between check and post. Do not retry;
                // the one local item was already committed regardless of notification outcome.
            }
        }

        private fun cancelNotification(context: Context): Boolean = try {
            val manager = context.getSystemService(NotificationManager::class.java)
            if (manager == null) false else {
                manager.cancel(NOTIFICATION_TAG, NOTIFICATION_ID)
                true
            }
        } catch (_: Exception) { false }

        private fun noArguments(call: MethodCall) { if (call.arguments != null) invalid() }

        private fun exact(call: MethodCall, vararg keys: String): Map<*, *> {
            val args = call.arguments as? Map<*, *> ?: invalid()
            if (args.keys != keys.toSet()) invalid()
            return args
        }

        private class ReminderError(val code: String, message: String) : Exception(message)
        private fun fail(code: String, message: String): Nothing = throw ReminderError(code, message)
        private fun invalid(): Nothing = fail("invalid_arguments", "本机提醒参数无效。")
    }
}

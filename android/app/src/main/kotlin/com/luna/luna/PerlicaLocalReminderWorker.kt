package com.luna.luna

import android.content.Context
import androidx.work.Worker
import androidx.work.WorkerParameters

/** One-shot offline work. No network constraint, chat state, or model client. */
internal class PerlicaLocalReminderWorker(context: Context, params: WorkerParameters) : Worker(context, params) {
    override fun doWork(): Result = try {
        PerlicaLocalReminder.runDue(applicationContext, id, runAttemptCount > 0) { isStopped }
        Result.success()
    } catch (_: Exception) {
        // Never request a retry. Expiration/duplicate checks still apply if Android restarts work.
        Result.failure()
    }
}

package com.luna.luna

import android.app.Activity
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Process
import android.os.SystemClock
import android.provider.DocumentsContract
import android.system.Os
import android.system.OsConstants
import android.system.StructStat
import androidx.annotation.Keep
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.Executors

/** An explicit local SAF operation, separate from ordinary Luna backup/restore. */
internal class PerlicaPocketBackupBridge(
    private val activity: Activity,
    private val pocket: PerlicaPocket,
) {
    companion object {
        const val OPEN = 4131
        const val CREATE = 4132
        private const val CHANNEL = "com.luna.luna/perlica_pocket_backup"
        private val RESTORE_APP_IDS = setOf("org.perlica.pocket", "org.perlica.pocket.new")
        private const val AUTHORITY = "com.android.externalstorage.documents"
        private const val MAX_SEALED = 2 * 1024 * 1024 + 52
        private const val SELECTION_MS = 120_000L
        private const val RESTORE_PLAN_MS = 120_000L
    }

    private enum class Purpose(val request: Int) { EXPORT(CREATE), PREVIEW(OPEN), RESTORE(OPEN) }
    private data class Picker(val generation: Long, val purpose: Purpose, val name: String?, val result: MethodChannel.Result)
    private data class Selection(val purpose: Purpose, val uri: Uri, val expires: Long)
    private data class RestorePlan(
        val token: String, val revision: String, val version: Int, val uri: Uri,
        val stamp: FileStamp, val digest: ByteArray, val expires: Long,
    )
    private data class FileStamp(val device: Long, val inode: Long, val size: Long, val modified: Long, val changed: Long)
    private data class Sealed(val bytes: ByteArray, val stamp: FileStamp)
    private data class Answer(val data: Map<String, Any>, val plan: RestorePlan? = null)
    private class Operation(val generation: Long, val restoreCommit: Boolean) {
        @Volatile var startedWriting = false
    }

    private val executor = Executors.newSingleThreadExecutor()
    // Serialize invalidation with the final config rename, not with PBKDF2, I/O
    // or slot staging. No code holding this gate acquires the Pocket store lock.
    private val pointerGate = Any()
    private var channel: MethodChannel? = null
    // Picker, selection, restore plan and operation are owned by the Activity main thread.
    private var picker: Picker? = null
    private var selection: Selection? = null
    private var restorePlan: RestorePlan? = null
    private var deferred: Pair<MethodChannel.Result, Boolean>? = null
    private var operation: Operation? = null
    @Volatile private var generation = 0L
    @Volatile private var resumed = false
    @Volatile private var closed = false

    fun configure(engine: FlutterEngine) {
        if (channel != null) invalidate()
        channel?.setMethodCallHandler(null)
        channel = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL).also { c ->
            c.setMethodCallHandler { call, result ->
                val args = call.arguments as? Map<*, *>
                // The codec's mutable byte array is owned here; never turn the
                // password into a String, even for validation or error handling.
                val password = args?.get("password") as? ByteArray
                val accepted = try {
                    if (closed || !pocket.backupOwnerCurrent() || activity.isFinishing || activity.isDestroyed) false
                    else if (call.method == "discard") {
                        require(args?.isEmpty() == true)
                        invalidate()
                        result.success(null)
                        true
                    }
                    else if (!resumed) false
                    else when (call.method) {
                        "chooseExport", "choosePreview", "chooseRestore" -> {
                            require(args?.isEmpty() == true)
                            val purpose = when (call.method) {
                                "chooseExport" -> Purpose.EXPORT
                                "choosePreview" -> Purpose.PREVIEW
                                else -> { requireRestoreApp(); Purpose.RESTORE }
                            }
                            choose(purpose, result)
                            true
                        }
                        "export", "preview" -> {
                            val export = call.method == "export"
                            require(args != null)
                            require(args.keys == (if (export) setOf("revision", "version", "password", "consent") else setOf("password", "consent")))
                            require(args["consent"] == true && password != null && password.size in 8..1024)
                            val revision = if (export) (args["revision"] as? String)?.also { require(it.length in 1..128) } ?: error("revision") else ""
                            val version = if (export) (args["version"] as? Int)?.also { require(it >= 0) } ?: error("version") else 0
                            start(export, revision, version, password, result)
                            true // worker owns clearing password from now on
                        }
                        "prepareRestore", "commitRestore" -> {
                            requireRestoreApp()
                            val commit = call.method == "commitRestore"
                            require(args != null)
                            val expected = setOf("revision", "version", "password", "consent")
                            require(args.keys == if (commit) expected + "token" else expected)
                            require(args["consent"] == true && password != null && password.size in 8..1024)
                            val revision = (args["revision"] as? String)?.also { require(it.length in 1..128) } ?: error("revision")
                            val version = (args["version"] as? Int)?.also { require(it in 0 until Int.MAX_VALUE) } ?: error("version")
                            if (commit) {
                                val token = (args["token"] as? String)?.also { require(it.length == 36) } ?: error("token")
                                startRestoreCommit(token, revision, version, password, result)
                            } else startRestorePrepare(revision, version, password, result)
                            true // worker owns clearing password from now on
                        }
                        else -> { result.notImplemented(); password?.fill(0); true }
                    }
                } catch (_: Exception) { false }
                if (!accepted) {
                    password?.fill(0)
                    invalidate()
                    refused(result, call.method == "commitRestore" && operation?.restoreCommit == true)
                }
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun choose(purpose: Purpose, result: MethodChannel.Result) {
        check(picker == null && deferred == null && operation == null)
        invalidate()
        val request = purpose.request
        val name = if (request == CREATE) "Perlica-Pocket-${UUID.randomUUID()}.pocket" else null
        val intent = Intent(if (request == CREATE) Intent.ACTION_CREATE_DOCUMENT else Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = if (request == CREATE) "application/octet-stream" else "*/*"
            putExtra(Intent.EXTRA_LOCAL_ONLY, true)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            if (name != null) {
                addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
                putExtra(Intent.EXTRA_TITLE, name)
            }
        }
        picker = Picker(generation, purpose, name, result)
        try { activity.startActivityForResult(intent, request) }
        catch (e: Exception) { picker = null; throw e }
    }

    // EXTRA_LOCAL_ONLY is a picker hint, NOT an access-control guarantee.
    // Accept only the system primary-storage DocumentsProvider document URI;
    // reject arbitrary content, file paths, tree grants, and cloud providers.
    private fun checkedUri(uri: Uri, expectedName: String?): Uri {
        check(uri.scheme == "content" && uri.authority == AUTHORITY && uri.query == null && uri.fragment == null)
        check(uri.pathSegments.size == 2 && uri.pathSegments.first() == "document")
        check(DocumentsContract.isDocumentUri(activity, uri))
        val provider = activity.packageManager.resolveContentProvider(AUTHORITY, 0) ?: error("provider")
        check(provider.packageName == "com.android.externalstorage" &&
            (provider.applicationInfo.flags and (ApplicationInfo.FLAG_SYSTEM or ApplicationInfo.FLAG_UPDATED_SYSTEM_APP)) != 0)
        val id = DocumentsContract.getDocumentId(uri)
        check(id.startsWith("primary:") && id.length <= 4096)
        val path = id.removePrefix("primary:")
        val components = path.split('/')
        check(components.all { it.isNotEmpty() && it != "." && it != ".." && '\\' !in it && '\u0000' !in it })
        // No access to other apps' private external directories, even if exposed
        // by a permissive DocumentsProvider on an older device.
        check(!path.startsWith("Android/", ignoreCase = true))
        if (expectedName != null) check(components.last() == expectedName)
        return uri
    }

    fun onResult(request: Int, code: Int, data: Intent?) {
        val p = picker ?: return
        if (p.purpose.request != request) return
        picker = null
        if (closed) return
        val selected = try {
            if (p.generation != generation || !pocket.backupOwnerCurrent() || code != Activity.RESULT_OK || data == null || data.data == null) false
            else {
                check(data.clipData == null || data.clipData!!.itemCount == 1)
                val uri = checkedUri(data.data!!, p.name)
                if (data.clipData != null) check(data.clipData!!.getItemAt(0).uri == uri)
                val permission = Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    (if (request == CREATE) Intent.FLAG_GRANT_WRITE_URI_PERMISSION else 0)
                check((data.flags and permission) == permission &&
                    activity.checkUriPermission(uri, Process.myPid(), Process.myUid(), permission) == PackageManager.PERMISSION_GRANTED)
                selection = Selection(p.purpose, uri, SystemClock.elapsedRealtime() + SELECTION_MS)
                true
            }
        } catch (_: Exception) {
            selection = null
            refused(p.result)
            return
        }
        // onActivityResult normally precedes onResume. Do not awaken Dart with a
        // usable selection until this very Activity is active again.
        if (resumed) p.result.success(mapOf("selected" to selected))
        else deferred = p.result to selected
    }

    fun onResume() {
        resumed = true
        deferred?.let { (result, selected) ->
            deferred = null
            val valid = selected && pocket.backupOwnerCurrent() && selection?.let { SystemClock.elapsedRealtime() < it.expires } == true
            if (!valid) selection = null
            result.success(mapOf("selected" to valid))
        }
    }

    fun onPause() {
        resumed = false
        if (picker == null) invalidate()
    }

    private fun invalidate() = synchronized(pointerGate) {
        generation++
        selection = null
        restorePlan = null
    }

    fun close() {
        closed = true
        resumed = false
        invalidate()
        picker?.let { refused(it.result) }
        picker = null
        deferred?.let { refused(it.first) }
        deferred = null
        channel?.setMethodCallHandler(null)
        channel = null
        // Do not abandon a queued runnable containing the sole password array.
        // Every worker clears it in finally, including after Activity destruction.
        executor.shutdown()
    }

    private fun requireCurrent(op: Operation) {
        check(!closed && resumed && generation == op.generation &&
            pocket.backupOwnerCurrent() && LunaForegroundState.isAppInForeground && !activity.isFinishing && !activity.isDestroyed)
    }

    private fun requireRestoreApp() {
        check(activity.packageName in RESTORE_APP_IDS && resumed && LunaForegroundState.isAppInForeground)
    }

    private fun takeSelection(purpose: Purpose): Selection {
        check(operation == null && picker == null && deferred == null)
        val selected = selection ?: error("selection")
        selection = null // URI is consumed once, on every outcome
        check(selected.purpose == purpose && SystemClock.elapsedRealtime() < selected.expires)
        return selected
    }

    private fun start(export: Boolean, revision: String, version: Int, password: ByteArray, result: MethodChannel.Result) {
        val selected = takeSelection(if (export) Purpose.EXPORT else Purpose.PREVIEW)
        runOperation(password, result) { op ->
            Answer(if (export) {
                export(selected.uri, op, revision, version, password)
                mapOf("ok" to true)
            } else preview(selected.uri, op, password))
        }
    }

    private fun startRestorePrepare(revision: String, version: Int, password: ByteArray, result: MethodChannel.Result) {
        val selected = takeSelection(Purpose.RESTORE)
        runOperation(password, result) { op ->
            pocket.checkBackupRestoreTarget(revision, version)
            val sealed = readSealed(selected.uri, op)
            try {
                val summary = archiveSummary(sealed.bytes, password)
                requireCurrent(op)
                pocket.checkBackupRestoreTarget(revision, version)
                val plan = RestorePlan(UUID.randomUUID().toString(), revision, version, selected.uri, sealed.stamp,
                    archiveDigest(sealed.bytes), SystemClock.elapsedRealtime() + RESTORE_PLAN_MS)
                Answer(summary + ("token" to plan.token), plan)
            } finally { sealed.bytes.fill(0) }
        }
    }

    private fun startRestoreCommit(token: String, revision: String, version: Int, password: ByteArray, result: MethodChannel.Result) {
        val plan = restorePlan
        restorePlan = null // Consume even on wrong token/revision/version, expiry, or I/O failure.
        check(operation == null && picker == null && deferred == null)
        check(plan != null && plan.token == token && plan.revision == revision && plan.version == version)
        check(SystemClock.elapsedRealtime() < plan.expires)
        runOperation(password, result, restoreCommit = true) { op ->
            val requirePlan = {
                requireCurrent(op)
                check(SystemClock.elapsedRealtime() < plan.expires)
            }
            requirePlan()
            pocket.checkBackupRestoreTarget(revision, version)
            val sealed = readSealed(plan.uri, op)
            val archive = try {
                requireSameSource(plan, sealed)
                requirePlan()
                nativeOpenForRestore(sealed.bytes, password) ?: error("restore")
            } finally { sealed.bytes.fill(0); password.fill(0) }
            try {
                requirePlan()
                Answer(pocket.commitBackupRestore(revision, version, archive,
                    requireCurrent = requirePlan,
                    beforeSlotWrite = { op.startedWriting = true },
                    verifySource = {
                        val current = readSealed(plan.uri, op)
                        try { requireSameSource(plan, current) }
                        finally { current.bytes.fill(0) }
                    },
                    finishPointer = { finish ->
                        synchronized(pointerGate) { requirePlan(); finish() }
                    }))
            } finally { archive.fill(0) }
        }
    }

    private fun archiveDigest(bytes: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").digest(bytes)

    private fun requireSameSource(plan: RestorePlan, sealed: Sealed) {
        check(sealed.stamp == plan.stamp && MessageDigest.isEqual(archiveDigest(sealed.bytes), plan.digest))
    }

    private fun runOperation(
        password: ByteArray, result: MethodChannel.Result, restoreCommit: Boolean = false, work: (Operation) -> Answer,
    ) {
        invalidate()
        val op = Operation(generation, restoreCommit)
        operation = op
        try {
            executor.execute {
                val answer = try {
                    requireCurrent(op)
                    LunaNativeBridge.ensureLoaded()
                    work(op).also { requireCurrent(op) }
                } catch (_: Exception) { null }
                catch (_: LinkageError) { null }
                finally { password.fill(0) }
                activity.runOnUiThread {
                    if (operation === op) operation = null
                    if (answer != null && runCatching { requireCurrent(op) }.isSuccess) {
                        if (answer.plan?.let { SystemClock.elapsedRealtime() >= it.expires } == true) refused(result)
                        else {
                            restorePlan = answer.plan
                            result.success(answer.data)
                        }
                    } else if (!closed || op.restoreCommit) refused(result, op.startedWriting)
                }
            }
        } catch (e: Exception) { operation = null; throw e }
    }

    private fun export(uri: Uri, op: Operation, revision: String, version: Int, password: ByteArray) {
        val snapshot = pocket.beginBackupExport(revision, version)
        try {
            val sealed = try { nativeSeal(snapshot.archive, password) ?: error("seal") }
                finally { snapshot.archive.fill(0); password.fill(0) }
            try {
                check(sealed.size in 53..MAX_SEALED)
                requireCurrent(op)
                // No truncation on open: ACTION_CREATE_DOCUMENT may have returned
                // an already existing document. Reject anything other than empty.
                val pfd = activity.contentResolver.openFileDescriptor(uri, "rw") ?: error("open")
                pfd.use {
                    val fd = pfd.fileDescriptor
                    val stat = Os.fstat(fd)
                    check(OsConstants.S_ISREG(stat.st_mode) && stat.st_size == 0L)
                    pocket.checkBackupExport(snapshot.lease, revision, version)
                    requireCurrent(op)
                    check(Os.lseek(fd, 0L, OsConstants.SEEK_SET) == 0L)
                    var offset = 0
                    while (offset < sealed.size) {
                        requireCurrent(op)
                        op.startedWriting = true // even a failed syscall is uncertain
                        val n = Os.write(fd, sealed, offset, minOf(8192, sealed.size - offset))
                        check(n > 0)
                        offset += n
                    }
                    Os.fsync(fd)
                    check(Os.fstat(fd).st_size == sealed.size.toLong())
                    check(Os.lseek(fd, 0L, OsConstants.SEEK_SET) == 0L)
                    val buffer = ByteArray(8192)
                    try {
                        offset = 0
                        while (offset < sealed.size) {
                            requireCurrent(op)
                            val n = Os.read(fd, buffer, 0, minOf(buffer.size, sealed.size - offset))
                            check(n > 0)
                            for (i in 0 until n) check(buffer[i] == sealed[offset + i])
                            offset += n
                        }
                        check(Os.read(fd, buffer, 0, 1) == 0)
                    } finally { buffer.fill(0) }
                    pocket.checkBackupExport(snapshot.lease, revision, version)
                    requireCurrent(op)
                }
            } finally { sealed.fill(0) }
        } finally {
            snapshot.archive.fill(0)
            pocket.endBackupExport(snapshot.lease)
        }
    }

    private fun fileStamp(stat: StructStat) = FileStamp(stat.st_dev, stat.st_ino, stat.st_size, stat.st_mtime, stat.st_ctime)

    private fun readSealed(uri: Uri, op: Operation): Sealed {
        requireCurrent(op)
        val pfd = activity.contentResolver.openFileDescriptor(uri, "r") ?: error("open")
        return pfd.use {
            val fd = pfd.fileDescriptor
            val stat = Os.fstat(fd)
            check(OsConstants.S_ISREG(stat.st_mode) && stat.st_size in 53L..MAX_SEALED.toLong())
            val bytes = ByteArray(stat.st_size.toInt())
            try {
                var offset = 0
                while (offset < bytes.size) {
                    requireCurrent(op)
                    val n = Os.read(fd, bytes, offset, minOf(8192, bytes.size - offset))
                    check(n > 0)
                    offset += n
                }
                val tail = ByteArray(1)
                try { check(Os.read(fd, tail, 0, 1) == 0) } finally { tail.fill(0) }
                val stamp = fileStamp(stat)
                check(stamp == fileStamp(Os.fstat(fd)))
                requireCurrent(op)
                Sealed(bytes, stamp)
            } catch (e: Exception) { bytes.fill(0); throw e }
        }
    }

    private fun archiveSummary(sealed: ByteArray, password: ByteArray): Map<String, Any> {
        val summary = nativePreview(sealed, password) ?: error("preview")
        check(summary.size == 4 && summary[0] in 1..2 && summary[1] in 0..4096 &&
            summary[2] in 0..summary[1] && summary[3] in 0..(summary[1] - summary[2]))
        return mapOf("ok" to true, "schema" to summary[0], "turns" to summary[1], "stickers" to summary[2], "voices" to summary[3])
    }

    private fun preview(uri: Uri, op: Operation, password: ByteArray): Map<String, Any> {
        val sealed = readSealed(uri, op)
        try {
            return archiveSummary(sealed.bytes, password)
        } finally { sealed.bytes.fill(0); password.fill(0) }
    }

    private fun refused(result: MethodChannel.Result, uncertain: Boolean = false) {
        result.error(if (uncertain) "POCKET_BACKUP_UNCONFIRMED" else "POCKET_BACKUP_FAILED", "Pocket backup unavailable.", null)
    }

    @Keep private external fun nativeSeal(archive: ByteArray, password: ByteArray): ByteArray?
    @Keep private external fun nativePreview(sealed: ByteArray, password: ByteArray): IntArray?
    @Keep private external fun nativeOpenForRestore(sealed: ByteArray, password: ByteArray): ByteArray?
}

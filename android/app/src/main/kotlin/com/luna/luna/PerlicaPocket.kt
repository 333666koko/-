package com.luna.luna

import android.app.Activity
import android.os.SystemClock
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.Proxy
import java.net.URI
import java.net.URL
import java.nio.charset.StandardCharsets
import java.security.KeyStore
import java.util.Arrays
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import javax.net.ssl.HttpsURLConnection

/** Isolated Perlica Pocket storage and explicitly-authorized OpenAI-compatible transport. */
internal class PerlicaPocket(private val activity: Activity) {
    companion object {
        private const val CHANNEL = "com.luna.luna/perlica_pocket"
        private val PHOTO_APP_IDS = setOf("org.perlica.pocket", "org.perlica.pocket.new")
        private const val KEY_ALIAS = "luna_perlica_pocket_aes_gcm_v1"
        private const val CONFIG_NAME = "perlica_pocket_config_v1.bin"
        private const val HISTORY_SLOT_0 = "perlica_pocket_profile_slot0_v1.bin"
        private const val HISTORY_SLOT_1 = "perlica_pocket_profile_slot1_v1.bin"
        private const val PRIVATE_DRAFT_NAME = "perlica_pocket_private_draft_v1.bin"
        private const val FORMAT = 1
        private const val TAG_BITS = 128
        private const val MAX_HISTORY = 2 * 1024 * 1024
        private const val MAX_KEY = 8192
        private const val MAX_FIELD = 2048
        private const val MAX_REQUEST = 256 * 1024
        private const val MAX_PHOTO_REQUEST = 2 * 1024 * 1024
        private const val MAX_PHOTO_TEXT = 64 * 1024
        private const val MAX_RESPONSE = 1024 * 1024
        private const val CONNECT_TIMEOUT_MS = 12_000
        private const val READ_TIMEOUT_MS = 30_000
        private const val PROBE_TIMEOUT_MS = 18_000L
        private const val PROBE_MAX_RESPONSE = 256 * 1024
        private const val PROBE_MAX_HEADER_CHARS = 16 * 1024
        private const val PROBE_MAX_MODELS = 100
        private const val PROBE_CHAT_SUFFIX = "/chat/completions"
        private val PROBE_KEY = Regex("[A-Za-z0-9._~+/=-]+")
        private val PROBE_MODEL_ID = Regex("[A-Za-z0-9_][A-Za-z0-9._:/-]*(?:@[0-9]{4,})?")
        private val PROBE_PRIVATE_FIELD = Regex(
            "(?:^|[._:/-])(?:password|passwd|secret|credentials?|authorization|bearer|api[-_]?key|private[-_]?key|access[-_]?token)(?:$|[._:/-])",
            RegexOption.IGNORE_CASE,
        )
        private val PROBE_CREDENTIAL_SHAPE = Regex(
            "(?:^|[./:])(?:sk-|gsk_|gh[pousr]_|xox[baprs]-|hf_|AIza[A-Za-z0-9_-]{20,}|(?:AKIA|ASIA)[A-Z0-9]{16})|eyJ[A-Za-z0-9_-]+\\.eyJ",
            RegexOption.IGNORE_CASE,
        )
        private val PROBE_NON_MODEL_ID = Regex(
            "^(?:https?|ftp|mailto|file|data|tel):|^[0-9]+(?:\\.[0-9]+){0,3}$",
            RegexOption.IGNORE_CASE,
        )
        private const val CIPHER = "AES/GCM/NoPadding"
        private val sharedLock = Any()
        @Volatile private var activePocket: PerlicaPocket? = null
        private var exportLease: Any? = null // shared across Activity handoff
        private val CONFIG_AAD = "com.luna.luna/perlica_pocket:config:v1".toByteArray(StandardCharsets.US_ASCII)
        private fun historyAad(version: Int, slot: Int) = "com.luna.luna/perlica_pocket:history:v1:$version:$slot".toByteArray(StandardCharsets.US_ASCII)
        // Deliberately independent of provider/config revision: a retained private
        // draft may be recovered after a configuration replacement, but only after
        // the caller proves the current revision and foreground PhotoScope.
        private val PRIVATE_DRAFT_AAD = "com.luna.luna/perlica_pocket:privateDraft:v1:owner:luna".toByteArray(StandardCharsets.US_ASCII)
        private const val MAX_PRIVATE_DRAFT_UTF8 = 16 * 1024
        private const val MAX_PRIVATE_DRAFT_UTF16 = 4096
        private const val MAX_PRIVATE_DRAFT_TOKEN = 128
    }

    private data class Config(
        val provider: String = "", val endpoint: String = "", val model: String = "",
        val key: String = "", val revision: String = "",
        val history: Boolean = false, val recall: Boolean = false, val initiative: Boolean = false,
        val historyVersion: Int = 0, val emptyHistoryValid: Boolean = true, val historySlot: Int = 0,
    ) { val configured get() = key.isNotEmpty() }

    private class ModelProbe(val id: String) {
        val deadline = SystemClock.elapsedRealtime() + PROBE_TIMEOUT_MS
        // All fields below are accessed under sharedLock.
        var cancelled = false
        var connection: HttpsURLConnection? = null
    }

    private class PhotoChat(val id: String, val requestedRevision: String) {
        // Protected by sharedLock; never set from unchecked Flutter input.
        var revision: String? = null
    }

    private val executor = Executors.newCachedThreadPool()
    private val probeTimer = Executors.newSingleThreadScheduledExecutor()
    private val active = ConcurrentHashMap<String, HttpURLConnection>()
    private val cancelled = ConcurrentHashMap.newKeySet<String>()
    private val pendingChatIds = ConcurrentHashMap.newKeySet<String>()
    private val chatBusy = AtomicBoolean(false)
    private var activeProbe: ModelProbe? = null  // protected by sharedLock
    private var photoChat: PhotoChat? = null  // protected by sharedLock
    @Volatile private var photoResumed = false
    private val foregroundGeneration = AtomicLong()
    private var draftConfigGeneration = 0L // protected by sharedLock
    private var pendingLocal = 0 // protected by sharedLock; includes queued calls
    @Volatile private var closed = false
    private var channel: MethodChannel? = null

    fun configure(engine: FlutterEngine) {
        synchronized(sharedLock) {
            if (activePocket !== this) {
                activePocket?.cancelActive()
                activePocket = this
            }
        }
        val methodChannel = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL)
        channel = methodChannel
        methodChannel.setMethodCallHandler { call, result ->
            if (closed) { result.error("POCKET_UNAVAILABLE", "Request unavailable.", null); return@setMethodCallHandler }
            if (call.method == "discoverModels" || call.method == "testModel") {
                startModelProbe(call, result)
                return@setMethodCallHandler
            }
            if (call.method == "cancelModelProbe") {
                // Handle on receipt, not after an executor race with discovery.
                try {
                    val id = boundedId(exact(call.arguments, "id")["id"])
                    synchronized(sharedLock) {
                        requireOwner()
                        if (activeProbe?.id == id) cancelProbeLocked()
                    }
                    result.success(null)
                } catch (_: Exception) {
                    result.error("POCKET_PROBE_FAILED", "Model probe unavailable.", null)
                }
                return@setMethodCallHandler
            }
            val isPhoto = call.method == "chatPhoto"
            val isDraft = call.method == "privateDraft" || call.method == "privateDraftToken" ||
                call.method == "savePrivateDraft" || call.method == "clearPrivateDraft"
            val draftForeground = if (isDraft) foregroundGeneration.get() else null
            if (isDraft && !isPhotoForeground()) {
                result.error("POCKET_UNAVAILABLE", "Pocket request refused.", null)
                return@setMethodCallHandler
            }
            var draftConfig: Long? = null
            val isChat = call.method == "chat" || isPhoto
            val chatId = if (isChat) try { boundedId((call.arguments as? Map<*, *>)?.get("id")) } catch (_: Exception) { null } else null
            var cancelledPhotoAtReceipt: PhotoChat? = null
            if (isChat) {
                if (chatId == null) { result.error("POCKET_INVALID", "Pocket request refused.", null); return@setMethodCallHandler }
                if (isPhoto && !isPhotoForeground()) { result.error("POCKET_UNAVAILABLE", "Pocket request refused.", null); return@setMethodCallHandler }
                val photo = if (isPhoto) {
                    val rev = try { boundedId((call.arguments as? Map<*, *>)?.get("revision")) } catch (_: Exception) { null }
                    if (rev.isNullOrBlank() || chatId.isBlank()) { result.error("POCKET_INVALID", "Pocket request refused.", null); return@setMethodCallHandler }
                    PhotoChat(chatId, rev)
                } else null
                val reserved = synchronized(sharedLock) {
                    if (activePocket !== this || closed || exportLease != null || activeProbe != null ||
                        (isPhoto && !isPhotoForeground()) || !chatBusy.compareAndSet(false, true)) false
                    else {
                        pendingChatIds.add(chatId)
                        photoChat = photo
                        true
                    }
                }
                if (!reserved) { result.error("POCKET_BUSY", "Pocket request refused.", null); return@setMethodCallHandler }
                if (photo != null) {
                    startPhotoChat(call, result, photo)
                    return@setMethodCallHandler
                }
            } else {
                val reserved = synchronized(sharedLock) {
                    if (activePocket !== this || closed || exportLease != null) false
                    else {
                        if (isDraft) draftConfig = draftConfigGeneration
                        // A finished socket does not end the photo reservation until
                        // its UI callback. Mark a matching cancel on receipt, not on
                        // the executor where the reply could overtake it.
                        if (call.method == "cancel") {
                            val args = call.arguments as? Map<*, *>
                            val photo = photoChat
                            if (photo != null && args != null && args.keys == setOf("revision", "id") &&
                                args["id"] == photo.id && args["revision"] == photo.requestedRevision) {
                                cancelled.add(photo.id)
                                cancelledPhotoAtReceipt = photo
                            }
                        }
                        pendingLocal++
                        true
                    }
                }
                if (!reserved) { result.error("POCKET_BUSY", "Pocket request refused.", null); return@setMethodCallHandler }
            }
            executor.execute {
                try {
                    val value = if (call.method == "chat") handleChat(call) else synchronized(sharedLock) {
                        requireOwner()
                        if (isDraft && (!isPhotoForeground() || draftForeground != foregroundGeneration.get() ||
                                draftConfig != draftConfigGeneration)) fail("POCKET_UNAVAILABLE")
                        handleLocal(call, cancelledPhotoAtReceipt)
                    }
                    activity.runOnUiThread { synchronized(sharedLock) {
                        if (!closed && !activity.isFinishing && activePocket === this) {
                            if (isDraft && (!isPhotoForeground() || draftForeground != foregroundGeneration.get() ||
                                    draftConfig != draftConfigGeneration)) {
                                result.error("POCKET_UNAVAILABLE", "Pocket request refused.", null)
                            } else result.success(value)
                        }
                    } }
                } catch (e: PocketError) {
                    activity.runOnUiThread { synchronized(sharedLock) { if (!closed && !activity.isFinishing && activePocket === this) result.error(e.code, "Pocket request refused.", null) } }
                } catch (_: Exception) {
                    activity.runOnUiThread { synchronized(sharedLock) { if (!closed && !activity.isFinishing && activePocket === this) result.error("POCKET_FAILED", "Pocket request failed.", null) } }
                } finally {
                    if (chatId != null) { pendingChatIds.remove(chatId); cancelled.remove(chatId); chatBusy.set(false) }
                    else synchronized(sharedLock) { pendingLocal-- }
                }
            }
        }
    }

    fun close() {
        closed = true
        channel?.setMethodCallHandler(null)
        channel = null
        active.values.forEach { it.disconnect() }
        active.clear()
        cancelled.clear()
        pendingChatIds.clear()
        synchronized(sharedLock) {
            photoChat = null
            cancelProbeLocked()
            if (activePocket === this) activePocket = null
        }
        probeTimer.shutdownNow()
        executor.shutdownNow()
    }

    private fun handleLocal(call: MethodCall, cancelledPhotoAtReceipt: PhotoChat?): Any = when (call.method) {
        "status" -> wire(readConfig())
        "privateDraft" -> readPrivateDraft(call)
        "privateDraftToken" -> readPrivateDraftToken(call)
        "savePrivateDraft" -> savePrivateDraft(call)
        "clearPrivateDraft" -> clearPrivateDraft(call)
        "configure" -> {
            val args = exact(call.arguments, "provider", "endpoint", "model", "apiKey", "consent", "revision")
            if (args["consent"] != true) fail("POCKET_CONSENT_REQUIRED")
            val old = readConfig()
            revision(args["revision"], old)
            val provider = field(args["provider"], 128)
            val endpoint = field(args["endpoint"], 4096)
            val model = field(args["model"], MAX_FIELD)
            val key = field(args["apiKey"], MAX_KEY)
            requireText(provider); requireText(model); requireText(key)
            validateEndpoint(endpoint)
            cancelProbeLocked()
            abortConnections()
            old.copy(provider = provider, endpoint = endpoint, model = model, key = key,
                revision = UUID.randomUUID().toString(), recall = false, initiative = false).also(::writeConfig)
            wire(readConfig())
        }
        "disconnect" -> {
            val args = exact(call.arguments, "revision"); val old = readConfig(); revision(args["revision"], old)
            cancelProbeLocked()
            abortConnections()
            writeConfig(old.copy(provider = "", endpoint = "", model = "", key = "", revision = UUID.randomUUID().toString(), recall = false, initiative = false))
            wire(readConfig())
        }
        "preferences" -> {
            val args = exact(call.arguments, "revision", "history", "recall", "initiative"); val old = readConfig(); revision(args["revision"], old)
            val history = args["history"] as? Boolean ?: fail("POCKET_INVALID")
            val recall = args["recall"] as? Boolean ?: fail("POCKET_INVALID")
            val initiative = args["initiative"] as? Boolean ?: fail("POCKET_INVALID")
            if ((recall || initiative) && !old.configured) fail("POCKET_NOT_CONFIGURED")
            cancelProbeLocked()
            if (old.recall != recall || old.initiative != initiative) abortConnections()
            writeConfig(old.copy(history = history, recall = recall, initiative = initiative, revision = UUID.randomUUID().toString()))
            wire(readConfig())
        }
        "clearHistory" -> {
            val args = exact(call.arguments, "revision"); requireOwner(); val old = readConfig(); revision(args["revision"], old)
            if (old.historyVersion == Int.MAX_VALUE) fail("POCKET_STALE")
            cancelProbeLocked()
            val next = old.copy(historyVersion = old.historyVersion + 1, emptyHistoryValid = true,
                historySlot = 1 - old.historySlot, revision = UUID.randomUUID().toString())
            writeConfig(next)
            requireConfig(next)
            // Pointer/epoch is committed first; all older slot AAD is now invalid.
            // Deletion is best-effort cleanup, never a recovery source.
            deleteSlot(HISTORY_SLOT_0); deleteSlot(HISTORY_SLOT_1)
            wire(readConfig()) + mapOf("version" to next.historyVersion)
        }
        "load" -> {
            val args = exact(call.arguments, "revision"); requireOwner(); val config = readConfig(); revision(args["revision"], config)
            if (!config.history) fail("POCKET_HISTORY_DISABLED")
            val bytes = if (config.emptyHistoryValid) null else readEncrypted(slotName(config.historySlot), historyAad(config.historyVersion, config.historySlot))
            try {
                if (bytes == null && !config.emptyHistoryValid) fail("POCKET_STORAGE_FAILED")
                mapOf("version" to config.historyVersion, "data" to if (bytes == null) "" else String(bytes, StandardCharsets.UTF_8))
            }
            finally { bytes?.let { Arrays.fill(it, 0) } }
        }
        "commit" -> {
            val args = exact(call.arguments, "revision", "version", "data"); val config = readConfig(); revision(args["revision"], config)
            requireOwner()
            if (!config.history) fail("POCKET_HISTORY_DISABLED")
            if ((args["version"] as? Int) != config.historyVersion || config.historyVersion == Int.MAX_VALUE) fail("POCKET_STALE")
            val data = args["data"] as? String ?: fail("POCKET_INVALID")
            val bytes = data.toByteArray(StandardCharsets.UTF_8)
            if (bytes.size > MAX_HISTORY) { Arrays.fill(bytes, 0); fail("POCKET_TOO_LARGE") }
            if (data.isNotEmpty()) try { JSONObject(data) } catch (_: Exception) { Arrays.fill(bytes, 0); fail("POCKET_INVALID") }
            synchronized(sharedLock) {
                requireOwner()
                val latest = readConfig(); revision(config.revision, latest)
                if (!latest.history || latest.historyVersion != config.historyVersion) fail("POCKET_STALE")
                val stored = if (latest.emptyHistoryValid) null else readEncrypted(
                    slotName(latest.historySlot), historyAad(latest.historyVersion, latest.historySlot))
                try {
                    if (latest.historyVersion > 0 && stored == null && !latest.emptyHistoryValid) fail("POCKET_STORAGE_FAILED")
                } finally { stored?.let { Arrays.fill(it, 0) } }
                val targetSlot = 1 - latest.historySlot
                val targetName = slotName(targetSlot)
                val targetVersion = latest.historyVersion + 1
                writeEncrypted(targetName, historyAad(targetVersion, targetSlot), bytes)
                val verified = readEncrypted(targetName, historyAad(targetVersion, targetSlot))
                    ?: fail("POCKET_STORAGE_FAILED")
                try { if (!Arrays.equals(bytes, verified)) fail("POCKET_STORAGE_FAILED") }
                finally { Arrays.fill(verified, 0) }
                // Single AtomicFile config write is the commit point. If interrupted
                // before it, the old pointer remains authoritative and old slot intact.
                val nextConfig = latest.copy(historyVersion = targetVersion, emptyHistoryValid = false, historySlot = targetSlot)
                writeConfig(nextConfig)
                requireConfig(nextConfig)
                // No rollback slot is retained after the pointer commits. Failure to
                // delete is harmless: readers only use the configured slot and AAD.
                deleteSlot(slotName(latest.historySlot))
            }
            Arrays.fill(bytes, 0)
            mapOf("version" to (config.historyVersion + 1))
        }
        "cancel" -> {
            val args = exact(call.arguments, "revision", "id"); requireOwner(); revision(args["revision"], readConfig())
            val id = boundedId(args["id"])
            if (id in pendingChatIds && (cancelledPhotoAtReceipt == null || photoChat === cancelledPhotoAtReceipt)) {
                cancelled.add(id); active[id]?.disconnect()
            }
            mapOf("cancelled" to true)
        }
        else -> fail("POCKET_INVALID")
    }

    /**
     * Private, user-retained input text. This is intentionally not history:
     * it has its own encrypted file/AAD, never enters backup/export, and is
     * never consulted by chat/provider code. The caller must be the current
     * PhotoScope owner in resumed foreground and present the current revision.
     */
    private fun privateDraftConfig(args: Map<*, *>): Config {
        requirePrivateDraftForeground()
        val config = readConfig(createKey = false)
        if (config.revision.isBlank() || !config.configured) fail("POCKET_NOT_CONFIGURED")
        val requestedRevision = args["revision"] as? String ?: fail("POCKET_INVALID")
        revision(requestedRevision, config)
        requirePrivateDraftForeground()
        return config
    }

    private fun requirePrivateDraftForeground() {
        if (!isPhotoForeground() || exportLease != null) fail("POCKET_UNAVAILABLE")
    }

    private fun readPrivateDraft(call: MethodCall): Map<String, String> {
        val args = exact(call.arguments, "revision")
        privateDraftConfig(args)
        val plain = readPrivateDraftEncrypted()
            ?: return mapOf("text" to "", "token" to "")
        return try {
            val record = parsePrivateDraft(plain)
            requirePrivateDraftForeground()
            mapOf("text" to record.first, "token" to record.second)
        } finally { Arrays.fill(plain, 0) }
    }

    // Token-only probe for save/delete. It never crosses the platform channel
    // with retained plaintext, and uses the same strict parser as restoration.
    private fun readPrivateDraftToken(call: MethodCall): Map<String, String> {
        val args = exact(call.arguments, "revision")
        privateDraftConfig(args)
        val plain = readPrivateDraftEncrypted()
            ?: return mapOf("token" to "")
        return try {
            val token = parsePrivateDraft(plain).second
            requirePrivateDraftForeground()
            mapOf("token" to token)
        } finally { Arrays.fill(plain, 0) }
    }

    private fun savePrivateDraft(call: MethodCall): Map<String, String> {
        val args = exact(call.arguments, "revision", "text", "consent", "previousToken")
        if (args["consent"] != true) fail("POCKET_CONSENT_REQUIRED")
        privateDraftConfig(args)
        val previousToken = args["previousToken"] as? String ?: fail("POCKET_INVALID")
        if (previousToken.length > MAX_PRIVATE_DRAFT_TOKEN || previousToken.any { it.isISOControl() }) {
            fail("POCKET_INVALID")
        }
        val existing = readPrivateDraftEncrypted()
        try {
            val currentToken = existing?.let { parsePrivateDraft(it).second } ?: ""
            // Save is a CAS operation. An empty previousToken means that the
            // caller observed no draft; it must not overwrite a newer draft.
            if (currentToken != previousToken) fail("POCKET_STALE")
        } finally { existing?.let { Arrays.fill(it, 0) } }
        val text = privateDraftText(args["text"])
        val token = UUID.randomUUID().toString()
        val plain = JSONObject().put("text", text).put("token", token)
            .toString().toByteArray(StandardCharsets.UTF_8)
        try {
            requirePrivateDraftForeground()
            writeEncrypted(PRIVATE_DRAFT_NAME, PRIVATE_DRAFT_AAD, plain)
            val verified = readPrivateDraftEncrypted()
                ?: fail("POCKET_STORAGE_FAILED")
            try {
                if (!Arrays.equals(plain, verified)) fail("POCKET_STORAGE_FAILED")
            } finally { Arrays.fill(verified, 0) }
            requirePrivateDraftForeground()
            return mapOf("token" to token)
        } finally { Arrays.fill(plain, 0) }
    }

    private fun clearPrivateDraft(call: MethodCall): Map<String, Boolean> {
        val args = exact(call.arguments, "revision", "token")
        privateDraftConfig(args)
        val token = args["token"] as? String ?: fail("POCKET_INVALID")
        if (token.isEmpty() || token.length > MAX_PRIVATE_DRAFT_TOKEN) fail("POCKET_INVALID")
        val plain = readPrivateDraftEncrypted()
            ?: return mapOf("cleared" to false)
        try {
            val storedToken = parsePrivateDraft(plain).second
            if (storedToken != token) return mapOf("cleared" to false)
        } finally { Arrays.fill(plain, 0) }
        // sharedLock is held by the channel's local dispatch. Re-read and
        // compare immediately before deletion so a concurrent save cannot be
        // accidentally removed. No retry is attempted after an I/O exception.
        val current = readPrivateDraftEncrypted()
            ?: return mapOf("cleared" to false)
        try { if (parsePrivateDraft(current).second != token) return mapOf("cleared" to false) }
        finally { Arrays.fill(current, 0) }
        requirePrivateDraftForeground()
        try { atomic(PRIVATE_DRAFT_NAME).delete() } catch (_: Exception) { fail("POCKET_STORAGE_FAILED") }
        readPrivateDraftEncrypted()?.let {
            Arrays.fill(it, 0)
            fail("POCKET_STORAGE_FAILED")
        }
        requirePrivateDraftForeground()
        return mapOf("cleared" to true)
    }

    private fun readPrivateDraftEncrypted(): ByteArray? {
        val file = java.io.File(activity.noBackupFilesDir, PRIVATE_DRAFT_NAME)
        if (java.io.File(activity.noBackupFilesDir, "$PRIVATE_DRAFT_NAME.new").exists() ||
            java.io.File(activity.noBackupFilesDir, "$PRIVATE_DRAFT_NAME.bak").exists()) {
            fail("POCKET_STORAGE_FAILED")
        }
        if (!file.exists()) return null
        return readEncrypted(PRIVATE_DRAFT_NAME, PRIVATE_DRAFT_AAD, createKey = false)
    }

    private fun privateDraftText(value: Any?): String {
        val text = value as? String ?: fail("POCKET_INVALID")
        if (text.isBlank() || text.length > MAX_PRIVATE_DRAFT_UTF16 ||
            text.any { it.isISOControl() && it != '\n' && it != '\r' && it != '\t' }) fail("POCKET_INVALID")
        val bytes = text.toByteArray(StandardCharsets.UTF_8)
        try { if (bytes.size > MAX_PRIVATE_DRAFT_UTF8) fail("POCKET_TOO_LARGE") }
        finally { Arrays.fill(bytes, 0) }
        return text
    }

    private fun parsePrivateDraft(bytes: ByteArray): Pair<String, String> {
        try {
            val j = JSONObject(String(bytes, StandardCharsets.UTF_8))
            if (j.keys().asSequence().toSet() != setOf("text", "token") ||
                j.opt("text") !is String || j.opt("token") !is String) fail("POCKET_STORAGE_FAILED")
            val text = j.getString("text")
            val textBytes = text.toByteArray(StandardCharsets.UTF_8)
            try {
                if (text.isEmpty() || text.length > MAX_PRIVATE_DRAFT_UTF16 || textBytes.size > MAX_PRIVATE_DRAFT_UTF8 ||
                    text.any { it.isISOControl() && it != '\n' && it != '\r' && it != '\t' }) {
                    fail("POCKET_STORAGE_FAILED")
                }
            } finally { Arrays.fill(textBytes, 0) }
            val token = j.getString("token")
            if (token.length !in 1..MAX_PRIVATE_DRAFT_TOKEN || token != token.trim() ||
                token.any { it.isISOControl() }) fail("POCKET_STORAGE_FAILED")
            val canonical = JSONObject().put("text", text).put("token", token)
                .toString().toByteArray(StandardCharsets.UTF_8)
            try { if (!Arrays.equals(canonical, bytes)) fail("POCKET_STORAGE_FAILED") }
            finally { Arrays.fill(canonical, 0) }
            return text to token
        } catch (e: PocketError) { throw e }
        catch (_: Exception) { fail("POCKET_STORAGE_FAILED") }
    }

    private fun handleChat(call: MethodCall): Any {
        val args = exact(call.arguments, "revision", "id", "messages", "consent", "includeContext")
        if (args["consent"] != true) fail("POCKET_CONSENT_REQUIRED")
        val includeContext = args["includeContext"] as? Boolean ?: fail("POCKET_INVALID")
        val config = synchronized(sharedLock) { requireOwner(); readConfig().also { revision(args["revision"], it); if (!it.configured) fail("POCKET_NOT_CONFIGURED") } }
        val id = boundedId(args["id"])
        val source = args["messages"] as? List<*> ?: fail("POCKET_INVALID")
        if (source.isEmpty() || source.size > 64) fail("POCKET_INVALID")
        // Context is exportable only when both durable history and recall are
        // enabled. Otherwise accept exactly the current system instruction and
        // current user turn; no prior assistant/user turns may cross the boundary.
        val allowContext = includeContext && config.history && config.recall
        if (source.size < 2 ||
            (source[0] as? Map<*, *>)?.get("role") != "system" ||
            (source[source.lastIndex] as? Map<*, *>)?.get("role") != "user") fail("POCKET_INVALID")
        if (!allowContext && source.size != 2) fail("POCKET_INVALID")
        val messages = JSONArray()
        var total = 0
        for ((index, item) in source.withIndex()) {
            val m = item as? Map<*, *> ?: fail("POCKET_INVALID")
            if (m.keys != setOf("role", "content")) fail("POCKET_INVALID")
            val role = m["role"] as? String ?: fail("POCKET_INVALID")
            if (role !in setOf("system", "user", "assistant")) fail("POCKET_INVALID")
            if ((index == 0 && role != "system") || (index > 0 && role == "system") ||
                (index == source.lastIndex && role != "user")) fail("POCKET_INVALID")
            val text = m["content"] as? String ?: fail("POCKET_INVALID")
            val bytes = text.toByteArray(StandardCharsets.UTF_8); total += bytes.size
            if (text.isEmpty() || bytes.size > 64 * 1024 || total > MAX_REQUEST) { Arrays.fill(bytes, 0); fail("POCKET_INVALID") }
            Arrays.fill(bytes, 0)
            messages.put(JSONObject().put("role", role).put("content", text))
        }
        val payload = JSONObject().put("model", config.model).put("messages", messages).toString().toByteArray(StandardCharsets.UTF_8)
        if (payload.size > MAX_REQUEST) { Arrays.fill(payload, 0); fail("POCKET_INVALID") }
        return postChat(config, id, payload)
    }

    private fun startPhotoChat(call: MethodCall, result: MethodChannel.Result, photo: PhotoChat) {
        executor.execute {
            val outcome = try {
                handlePhotoChat(call, photo) to null
            } catch (e: PocketError) {
                null to e.code
            } catch (_: Exception) {
                null to "POCKET_FAILED"
            }
            activity.runOnUiThread {
                synchronized(sharedLock) {
                    try {
                        if (!closed && !activity.isFinishing && !activity.isDestroyed && activePocket === this) {
                            // Keep the reservation through delivery, so cancellation, app stop,
                            // config invalidation and export cannot slip into the result queue.
                            requirePhoto(photo)
                            val (value, error) = outcome
                            if (value != null) result.success(value)
                            else result.error(error ?: "POCKET_FAILED", "Pocket request refused.", null)
                        }
                    } catch (e: PocketError) {
                        result.error(e.code, "Pocket request refused.", null)
                    } finally {
                        if (photoChat === photo) {
                            photoChat = null
                            pendingChatIds.remove(photo.id)
                            cancelled.remove(photo.id)
                            chatBusy.set(false)
                        }
                    }
                }
            }
        }
    }

    private fun isPhotoForeground(): Boolean = activity.packageName in PHOTO_APP_IDS &&
        photoResumed && LunaForegroundState.isAppInForeground && !activity.isFinishing && !activity.isDestroyed

    fun resumePhotoScope() { foregroundGeneration.incrementAndGet(); photoResumed = true }

    fun pausePhotoScope() {
        photoResumed = false
        foregroundGeneration.incrementAndGet()
        val connection = synchronized(sharedLock) {
            photoChat?.let { current ->
                cancelled.add(current.id)
                active[current.id]
            }
        }
        // Invalidate on the lifecycle thread, but never disconnect a socket on it.
        if (connection != null) try {
            executor.execute { runCatching { connection.disconnect() } }
        } catch (_: java.util.concurrent.RejectedExecutionException) {
            // Already closing; active-scope checks still deny result delivery.
        }
    }

    // Caller holds sharedLock; the stop/handoff path also marks pending IDs.
    private fun requirePhoto(photo: PhotoChat) {
        requireOwner()
        if (photoChat !== photo || photo.id !in pendingChatIds || photo.id in cancelled) fail("POCKET_CANCELLED")
        if (!isPhotoForeground() || exportLease != null) fail("POCKET_UNAVAILABLE")
    }

    private fun photoText(value: Any?): String {
        val text = field(value, MAX_PHOTO_TEXT)
        if (text.isBlank() || text.any { it.isISOControl() && it != '\n' && it != '\r' && it != '\t' }) fail("POCKET_INVALID")
        val bytes = text.toByteArray(StandardCharsets.UTF_8)
        try { if (bytes.size > MAX_PHOTO_TEXT) fail("POCKET_INVALID") }
        finally { Arrays.fill(bytes, 0) }
        return text
    }

    private fun handlePhotoChat(call: MethodCall, photo: PhotoChat): Any {
        val args = exact(call.arguments, "revision", "id", "system", "text", "mime", "base64", "consent")
        if (args["consent"] != true) fail("POCKET_CONSENT_REQUIRED")
        if (args["revision"] != photo.requestedRevision || args["id"] != photo.id) fail("POCKET_INVALID")
        val config = synchronized(sharedLock) {
            requirePhoto(photo)
            readConfig(createKey = false).also {
                revision(photo.requestedRevision, it)
                if (!it.configured) fail("POCKET_NOT_CONFIGURED")
                photo.revision = it.revision
            }
        }
        val system = photoText(args["system"])
        val text = photoText(args["text"])
        val mime = field(args["mime"], 16)
        val encoded = field(args["base64"], PerlicaPocketPhoto.MAX_BASE64_CHARS)
        if (!PerlicaPocketPhoto.isSafeStaticImage(mime, encoded)) fail("POCKET_INVALID")
        synchronized(sharedLock) { requirePhoto(photo) }
        val content = JSONArray().put(JSONObject().put("type", "text").put("text", text))
            .put(JSONObject().put("type", "image_url").put("image_url", JSONObject().put("url", "data:$mime;base64,$encoded")))
        val messages = JSONArray().put(JSONObject().put("role", "system").put("content", system))
            .put(JSONObject().put("role", "user").put("content", content))
        val payload = JSONObject().put("model", config.model).put("messages", messages).put("stream", false)
            .toString().toByteArray(StandardCharsets.UTF_8)
        if (payload.size > MAX_PHOTO_REQUEST) { Arrays.fill(payload, 0); fail("POCKET_INVALID") }
        return postChat(config, photo.id, payload, photo)
    }

    private fun postChat(config: Config, id: String, payload: ByteArray, photo: PhotoChat? = null): Any {
        var connection: HttpURLConnection? = null
        try {
            synchronized(sharedLock) {
                requireOwner()
                if (closed) fail("POCKET_UNAVAILABLE")
                if (cancelled.contains(id)) fail("POCKET_CANCELLED")
                if (photo != null) requirePhoto(photo)
                revision(config.revision, readConfig(createKey = photo == null))
                validateEndpoint(config.endpoint)
                connection = URL(config.endpoint).openConnection(Proxy.NO_PROXY) as? HttpURLConnection ?: fail("POCKET_INVALID")
                if (photo != null && connection !is HttpsURLConnection) fail("POCKET_INVALID")
                if (cancelled.contains(id)) fail("POCKET_CANCELLED")
                if (active.putIfAbsent(id, connection!!) != null) fail("POCKET_BUSY")
            }
            val conn = connection ?: fail("POCKET_PROVIDER_FAILED")
            conn.instanceFollowRedirects = false
            conn.connectTimeout = CONNECT_TIMEOUT_MS; conn.readTimeout = READ_TIMEOUT_MS
            conn.requestMethod = "POST"; conn.doOutput = true
            synchronized(sharedLock) {
                requireOwner()
                if (photo != null) requirePhoto(photo)
                revision(config.revision, readConfig(createKey = photo == null))
                if (closed || cancelled.contains(id) || active[id] !== conn) fail("POCKET_CANCELLED")
                conn.setRequestProperty("Content-Type", "application/json; charset=utf-8")
                conn.setRequestProperty("Authorization", "Bearer ${config.key}")
                conn.setFixedLengthStreamingMode(payload.size)
                if (photo != null) {
                    conn.useCaches = false
                    conn.setRequestProperty("Cache-Control", "no-store")
                    conn.setRequestProperty("Connection", "close")
                }
            }
            // One application dispatch. Fixed-length streaming avoids buffering for
            // replay and no application retry/redirect/fallback is attempted. System
            // HTTPS may recover initial connections; cancel cannot recall sent bytes.
            if (photo == null) conn.outputStream.use { it.write(payload) }
            else {
                synchronized(sharedLock) { requirePhoto(photo); if (active[id] !== conn) fail("POCKET_CANCELLED") }
                conn.outputStream.use { output ->
                    var offset = 0
                    while (offset < payload.size) {
                        synchronized(sharedLock) { requirePhoto(photo); if (active[id] !== conn) fail("POCKET_CANCELLED") }
                        val count = minOf(16 * 1024, payload.size - offset)
                        output.write(payload, offset, count)
                        offset += count
                    }
                }
            }
            if (closed) fail("POCKET_UNAVAILABLE")
            if (cancelled.contains(id)) fail("POCKET_CANCELLED")
            if (photo != null) synchronized(sharedLock) { requirePhoto(photo) }
            if (conn.responseCode !in 200..299) fail("POCKET_PROVIDER_FAILED")
            val input = conn.inputStream
            val bytes = input.use { stream ->
                val out = ByteArrayOutputStream(); val buf = ByteArray(8192)
                try {
                    while (true) {
                        if (closed || active[id] !== connection || cancelled.contains(id)) fail("POCKET_CANCELLED")
                        if (photo != null) synchronized(sharedLock) { requirePhoto(photo) }
                        val n = stream.read(buf); if (n < 0) break
                        if (out.size() + n > MAX_RESPONSE) fail("POCKET_PROVIDER_FAILED")
                        out.write(buf, 0, n)
                    }
                    out.toByteArray()
                } finally { Arrays.fill(buf, 0) }
            }
            try {
                val root = if (photo == null) JSONObject(String(bytes, StandardCharsets.UTF_8)) else parseProbeBody(bytes)
                if (photo != null && !root.isNull("error")) fail("POCKET_PROVIDER_FAILED")
                val choices = root.getJSONArray("choices"); if (choices.length() < 1) fail("POCKET_PROVIDER_FAILED")
                val choice = choices.getJSONObject(0)
                if (choice.optString("finish_reason") != "stop") fail("POCKET_PROVIDER_FAILED")
                val message = choice.getJSONObject("message")
                if (photo == null) {
                    if (message.has("tool_calls") || message.has("function_call")) fail("POCKET_PROVIDER_FAILED")
                } else {
                    if (!message.isNull("tool_calls") || !message.isNull("function_call") ||
                        (message.has("role") && message.opt("role") != "assistant")) fail("POCKET_PROVIDER_FAILED")
                }
                val text = message.opt("content") as? String ?: fail("POCKET_PROVIDER_FAILED")
                if (text.isEmpty() || text.toByteArray(StandardCharsets.UTF_8).size > MAX_RESPONSE || text.contains(config.key)) fail("POCKET_PROVIDER_FAILED")
                if (photo != null && (text.isBlank() || text.contains(config.key, ignoreCase = true))) fail("POCKET_PROVIDER_FAILED")
                synchronized(sharedLock) {
                    requireOwner()
                    if (photo != null) requirePhoto(photo)
                    revision(config.revision, readConfig(createKey = photo == null))
                    if (closed || cancelled.contains(id) || active[id] !== conn) fail("POCKET_CANCELLED")
                }
                return mapOf("id" to id, "text" to text)
            } finally { Arrays.fill(bytes, 0) }
        } catch (e: PocketError) { throw e }
        catch (_: Exception) { if (cancelled.contains(id) || active[id] !== connection) fail("POCKET_CANCELLED"); fail("POCKET_PROVIDER_FAILED") }
        finally { Arrays.fill(payload, 0); if (connection != null) { active.remove(id, connection); connection.disconnect() } }
    }

    private fun startModelProbe(call: MethodCall, result: MethodChannel.Result) {
        val refused = { result.error("POCKET_PROBE_FAILED", "Model probe unavailable.", null) }
        val discovery = call.method == "discoverModels"
        val args: Map<*, *>
        val probe: ModelProbe
        try {
            args = if (discovery) exact(call.arguments, "revision", "id", "endpoint", "apiKey", "consent")
            else exact(call.arguments, "revision", "id", "endpoint", "apiKey", "model", "consent")
            if (args["consent"] != true) fail("POCKET_CONSENT_REQUIRED")
            val id = boundedId(args["id"])
            probe = synchronized(sharedLock) {
                requireOwner()
                if (!LunaForegroundState.isAppInForeground || activity.isFinishing || exportLease != null || activeProbe != null || chatBusy.get()) {
                    fail("POCKET_UNAVAILABLE")
                }
                ModelProbe(id).also { activeProbe = it }
            }
        } catch (_: Exception) {
            refused()
            return
        }
        val timeout = probeTimer.schedule({
            synchronized(sharedLock) { if (activeProbe === probe) cancelProbeLocked() }
            activity.runOnUiThread {
                synchronized(sharedLock) {
                    if (activeProbe === probe) {
                        activeProbe = null
                        if (!closed && !activity.isFinishing && activePocket === this) refused()
                    }
                }
            }
        }, PROBE_TIMEOUT_MS, TimeUnit.MILLISECONDS)
        executor.execute {
            val value = try { handleModelProbe(args, probe, discovery) } catch (_: Exception) { null }
            activity.runOnUiThread {
                synchronized(sharedLock) {
                    if (activeProbe !== probe) return@synchronized
                    val usable = probeIsCurrent(probe)
                    activeProbe = null
                    timeout.cancel(false)
                    if (!closed && !activity.isFinishing && activePocket === this) {
                        if (value != null && usable) result.success(value) else refused()
                    }
                }
            }
        }
    }

    private fun probeIsCurrent(probe: ModelProbe): Boolean = !closed && activePocket === this &&
        activeProbe === probe && !probe.cancelled && LunaForegroundState.isAppInForeground &&
        !activity.isFinishing && SystemClock.elapsedRealtime() < probe.deadline

    private fun requireProbe(probe: ModelProbe) {
        if (!probeIsCurrent(probe)) fail("POCKET_CANCELLED")
    }

    // Mark cancellation before asking the transport to close. Avoid blocking the
    // Activity lifecycle or the probe deadline on socket I/O.
    private fun cancelProbeLocked() {
        val probe = activeProbe ?: return
        probe.cancelled = true
        val conn = probe.connection ?: return
        probe.connection = null
        executor.execute { try { conn.disconnect() } catch (_: Exception) {} }
    }

    private fun handleModelProbe(args: Map<*, *>, probe: ModelProbe, discovery: Boolean): Map<String, Any> {
        val endpoint = field(args["endpoint"], 4096)
        val target = modelProbeUrl(endpoint, discovery)
        val suppliedKey = field(args["apiKey"], MAX_KEY)
        val model = if (discovery) null else field(args["model"], 128)
        val conn = target.openConnection(Proxy.NO_PROXY) as? HttpsURLConnection ?: fail("POCKET_INVALID")
        var payload: ByteArray? = null
        try {
            conn.instanceFollowRedirects = false
            conn.useCaches = false
            conn.connectTimeout = 9_000
            conn.readTimeout = 9_000
            conn.requestMethod = if (discovery) "GET" else "POST"
            conn.setRequestProperty("Accept", "application/json")
            conn.setRequestProperty("Accept-Encoding", "identity")
            conn.setRequestProperty("Connection", "close")
            conn.setRequestProperty("User-Agent", "Luna-Pocket-ModelProbe/1.0")
            val key = synchronized(sharedLock) {
                requireProbe(probe)
                val config = readConfig(createKey = false)
                revision(args["revision"], config)
                // The only fallback is the isolated Pocket slot, at its exact
                // saved address and after the explicit consent flag above.
                // No ordinary-role/provider storage is touched.
                val selected = suppliedKey.ifEmpty {
                    if (!config.configured || endpoint != config.endpoint) fail("POCKET_NOT_CONFIGURED")
                    config.key
                }
                if (!PROBE_KEY.matches(selected) || selected.length > MAX_KEY) fail("POCKET_INVALID")
                if (model != null) {
                    if (!validProbeModel(model, selected)) fail("POCKET_INVALID")
                    val body = JSONObject().put("model", model)
                        .put("messages", JSONArray().put(JSONObject().put("role", "user").put("content", "Reply with OK.")))
                        .put("max_tokens", 16).put("stream", false).toString().toByteArray(StandardCharsets.UTF_8)
                    payload = body
                    conn.doOutput = true
                    conn.setFixedLengthStreamingMode(body.size)
                    conn.setRequestProperty("Content-Type", "application/json; charset=utf-8")
                }
                conn.setRequestProperty("Authorization", "Bearer $selected")
                probe.connection = conn
                selected
            }
            // One application dispatch, without fallback or retry. This uses
            // system HTTPS: transport-internal recovery is not an exactly-once
            // guarantee, and cancelling cannot recall already transmitted bytes.
            synchronized(sharedLock) { requireProbe(probe) }
            payload?.let { body -> conn.outputStream.use { it.write(body) } }
            synchronized(sharedLock) { requireProbe(probe) }
            if (conn.responseCode !in 200..299) fail("POCKET_PROVIDER_FAILED")
            checkProbeHeaders(conn)
            val buffer = ByteArray(8192)
            val response = try {
                conn.inputStream.use { input ->
                    val out = ByteArrayOutputStream()
                    while (true) {
                        synchronized(sharedLock) { requireProbe(probe) }
                        val count = input.read(buffer)
                        if (count < 0) break
                        if (out.size() + count > PROBE_MAX_RESPONSE) fail("POCKET_PROVIDER_FAILED")
                        out.write(buffer, 0, count)
                    }
                    out.toByteArray()
                }
            } finally { Arrays.fill(buffer, 0) }
            try {
                val root = parseProbeBody(response)
                if (!root.isNull("error")) fail("POCKET_PROVIDER_FAILED")
                val safeResult = if (discovery) {
                    val rows = root.optJSONArray("data") ?: fail("POCKET_PROVIDER_FAILED")
                    val models = linkedSetOf<String>()
                    for (i in 0 until minOf(rows.length(), 4096)) {
                        val id = rows.optJSONObject(i)?.opt("id") as? String ?: continue
                        if (validProbeModel(id, key)) models.add(id)
                        if (models.size == PROBE_MAX_MODELS) break
                    }
                    mapOf("id" to probe.id, "models" to models.toList())
                } else {
                    val message = root.optJSONArray("choices")?.optJSONObject(0)?.optJSONObject("message")
                    val content = message?.opt("content") as? String
                    val ok = message != null && message.opt("role") == "assistant" &&
                        message.isNull("tool_calls") && message.isNull("function_call") &&
                        !content.isNullOrBlank() && !content.contains(key, ignoreCase = true)
                    mapOf("id" to probe.id, "ok" to ok)
                }
                synchronized(sharedLock) { requireProbe(probe) }
                return safeResult
            } finally { Arrays.fill(response, 0) }
        } finally {
            payload?.let { Arrays.fill(it, 0) }
            synchronized(sharedLock) { probe.connection = null }
            conn.disconnect()
        }
    }

    private fun modelProbeUrl(endpoint: String, discovery: Boolean): URL {
        validateEndpoint(endpoint)
        val parsed = URI(endpoint)
        val path = parsed.path ?: fail("POCKET_INVALID")
        val authority = parsed.rawAuthority ?: fail("POCKET_INVALID")
        if (parsed.host.isNullOrBlank() || parsed.rawUserInfo != null || endpoint.any { it.code !in 0x21..0x7e } ||
            authority.contains('@') || authority.endsWith(':') || parsed.port == 0 ||
            parsed.normalize() != parsed || path.any { it.isISOControl() || it == '\\' || it == '\uFFFD' } ||
            path.split('/').any { it == "." || it == ".." }) fail("POCKET_INVALID")
        if (!discovery) return parsed.toURL()
        // Keep the exact authority and configured API prefix. The existing
        // chat parser also accepts a trailing slash, so remove only that suffix.
        return URI(endpoint.removeSuffix("/").removeSuffix(PROBE_CHAT_SUFFIX) + "/models").toURL()
    }

    private fun checkProbeHeaders(conn: HttpsURLConnection) {
        val headers = conn.headerFields
        if (headers.size > 64 || headers.values.any { it.size > 32 }) fail("POCKET_PROVIDER_FAILED")
        val headerSize = headers.entries.sumOf { (name, values) ->
            (name?.length ?: 0).toLong() + values.sumOf { it.length.toLong() }
        }
        if (headerSize > PROBE_MAX_HEADER_CHARS) fail("POCKET_PROVIDER_FAILED")
        val lengths = headers.entries.filter { (name, _) -> name?.equals("Content-Length", ignoreCase = true) == true }
            .flatMap { it.value }
        if (lengths.isNotEmpty() && lengths.singleOrNull()?.toLongOrNull()?.let { it in 0L..PROBE_MAX_RESPONSE.toLong() } != true) {
            fail("POCKET_PROVIDER_FAILED")
        }
        val encoding = conn.getHeaderField("Content-Encoding")
        if (encoding != null && !encoding.equals("identity", ignoreCase = true)) fail("POCKET_PROVIDER_FAILED")
    }

    private fun parseProbeBody(bytes: ByteArray): JSONObject {
        // Android JSONTokener is recursive. Limit depth before calling it.
        val text = String(bytes, StandardCharsets.UTF_8)
        var depth = 0
        var quote = '\u0000'
        var escaped = false
        for (c in text) {
            if (quote != '\u0000') {
                if (escaped) escaped = false
                else if (c == '\\') escaped = true
                else if (c == quote) quote = '\u0000'
            } else {
                when (c) {
                    '"' -> quote = c
                    '[', '{' -> {
                        depth++
                        if (depth > 16) fail("POCKET_PROVIDER_FAILED")
                    }
                    ']', '}' -> {
                        depth--
                        if (depth < 0) fail("POCKET_PROVIDER_FAILED")
                    }
                    '\'', '/', '#' -> fail("POCKET_PROVIDER_FAILED") // No single quotes or comments.
                    else -> Unit
                }
            }
        }
        if (depth != 0 || quote != '\u0000') fail("POCKET_PROVIDER_FAILED")
        val tokener = org.json.JSONTokener(text)
        val root = tokener.nextValue() as? JSONObject ?: fail("POCKET_PROVIDER_FAILED")
        if (tokener.nextClean() != '\u0000') fail("POCKET_PROVIDER_FAILED")
        return root
    }

    private fun validProbeModel(model: String, key: String): Boolean = model.length in 1..128 &&
        PROBE_MODEL_ID.matches(model) && !model.contains("//") && !PROBE_PRIVATE_FIELD.containsMatchIn(model) &&
        !PROBE_CREDENTIAL_SHAPE.containsMatchIn(model) && !PROBE_NON_MODEL_ID.containsMatchIn(model) &&
        !model.contains(key, ignoreCase = true)

    private fun wire(c: Config) = mapOf("configured" to c.configured, "provider" to c.provider, "endpoint" to c.endpoint,
        "model" to c.model, "revision" to c.revision, "history" to c.history, "recall" to c.recall, "initiative" to c.initiative)

    // This is the only backup config read path into the isolated Pocket store. Unlike
    // AtomicFile.openRead(), it NEVER promotes a .bak, removes a .new, or creates
    // a Keystore alias. Only the authenticated current pointer's slot is read.
    private fun backupConfig(revision: String, version: Int, canonicalConfig: Boolean = false): Config {
        requireOwner()
        if (chatBusy.get() || pendingChatIds.isNotEmpty() || active.isNotEmpty() || activeProbe != null || pendingLocal != 0) fail("POCKET_BUSY")
        rejectBackupRecoveryFiles()
        val c = readConfig(createKey = false, backupRead = true, canonical = canonicalConfig)
        revision(revision, c)
        if (version != c.historyVersion || !c.configured || !c.history) fail("POCKET_STALE")
        if (c.historyVersion == 0 && !c.emptyHistoryValid) fail("POCKET_STORAGE_FAILED")
        return c
    }

    private fun rejectBackupRecoveryFiles() {
        for (name in listOf(CONFIG_NAME, HISTORY_SLOT_0, HISTORY_SLOT_1)) {
            if (java.io.File(activity.noBackupFilesDir, "$name.new").exists() ||
                java.io.File(activity.noBackupFilesDir, "$name.bak").exists()) fail("POCKET_STORAGE_FAILED")
        }
    }

    internal data class ExportSnapshot(val lease: Any, val archive: ByteArray)

    internal fun backupOwnerCurrent(): Boolean = !closed && activePocket === this

    internal fun beginBackupExport(revision: String, version: Int): ExportSnapshot = synchronized(sharedLock) {
        if (exportLease != null || !LunaForegroundState.isAppInForeground) fail("POCKET_BUSY")
        val c = backupConfig(revision, version)
        val bytes = if (c.emptyHistoryValid) {
            // An empty pointer intentionally authorizes no old slot, including
            // any stale residue after a successful clear.
            ("{\"schema\":1,\"epoch\":0,\"mind\":{\"schema\":1,\"scope\":\"perlica-private-mobile-v1\",\"feedback\":[]}," +
                "\"agenda\":{\"schema\":1,\"scope\":\"perlica-private-mobile-v1\"},\"turns\":[]}").toByteArray(StandardCharsets.UTF_8)
        } else readEncrypted(slotName(c.historySlot), historyAad(c.historyVersion, c.historySlot),
            createKey = false, backupRead = true) ?: fail("POCKET_STORAGE_FAILED")
        ExportSnapshot(Any(), bytes).also { exportLease = it.lease }
    }

    internal fun checkBackupExport(lease: Any, revision: String, version: Int) = synchronized(sharedLock) {
        if (exportLease !== lease || !LunaForegroundState.isAppInForeground) fail("POCKET_UNAVAILABLE")
        backupConfig(revision, version)
        Unit
    }

    internal fun endBackupExport(lease: Any) = synchronized(sharedLock) {
        if (exportLease === lease) exportLease = null
    }

    // No passive reads infer an empty archive from missing/corrupt storage. Only
    // the authenticated empty pointer (fresh epoch or committed clear) qualifies.
    private fun backupEmptyTarget(revision: String, version: Int): Config {
        if (exportLease != null || !LunaForegroundState.isAppInForeground || activity.packageName !in PHOTO_APP_IDS) {
            fail("POCKET_UNAVAILABLE")
        }
        val c = backupConfig(revision, version, canonicalConfig = true)
        if (!c.emptyHistoryValid || c.historyVersion == Int.MAX_VALUE ||
            c.historySlot != c.historyVersion % 2) fail("POCKET_STALE")
        requireText(c.provider); field(c.provider, 128)
        validateEndpoint(c.endpoint)
        requireText(c.model); field(c.model, MAX_FIELD)
        requireText(c.key); field(c.key, MAX_KEY)
        return c
    }

    internal fun checkBackupRestoreTarget(revision: String, version: Int) = synchronized(sharedLock) {
        backupEmptyTarget(revision, version)
        Unit
    }

    private fun requireRestoredSlot(name: String, aad: ByteArray, archive: ByteArray) {
        val bytes = readEncrypted(name, aad, createKey = false, backupRead = true) ?: fail("POCKET_STORAGE_FAILED")
        try { if (!Arrays.equals(bytes, archive)) fail("POCKET_STORAGE_FAILED") }
        finally { Arrays.fill(bytes, 0) }
    }

    internal fun commitBackupRestore(
        revision: String, version: Int, archive: ByteArray,
        requireCurrent: () -> Unit, beforeSlotWrite: () -> Unit,
        verifySource: () -> Unit, finishPointer: (() -> Unit) -> Unit,
    ): Map<String, Any> {
        if (archive.isEmpty() || archive.size > MAX_HISTORY) fail("POCKET_TOO_LARGE")
        val nextVersion = version + 1
        val old = synchronized(sharedLock) {
            requireCurrent()
            val current = backupEmptyTarget(revision, version)
            val targetSlot = 1 - current.historySlot
            val name = slotName(targetSlot)
            val aad = historyAad(nextVersion, targetSlot)
            writeRestoreEncrypted(name, aad, archive, beforeWrite = {
                requireCurrent()
                beforeSlotWrite() // subsequent failures cannot prove that a write did not occur
            }, finish = { finish -> requireCurrent(); finish() })
            rejectBackupRecoveryFiles()
            requireRestoredSlot(name, aad, archive)
            current
        }

        // SAF may block. Don't hold sharedLock while re-opening the external file.
        // Any intervening Pocket writer is caught by CAS and slot read-back below.
        verifySource()

        return synchronized(sharedLock) {
            requireCurrent()
            if (backupEmptyTarget(revision, version) != old) fail("POCKET_STALE")
            val targetSlot = 1 - old.historySlot
            val name = slotName(targetSlot)
            val aad = historyAad(nextVersion, targetSlot)
            requireRestoredSlot(name, aad, archive)
            val next = old.copy(historyVersion = nextVersion, emptyHistoryValid = false, historySlot = targetSlot,
                revision = UUID.randomUUID().toString(), history = true, recall = false, initiative = false)
            val bytes = configBytes(next)
            try {
                // The only authority switch. No deletion of the previous active
                // slot, no rollback, and no legacy AtomicFile.openRead recovery.
                draftConfigGeneration++
                writeRestoreEncrypted(CONFIG_NAME, CONFIG_AAD, bytes, beforeWrite = requireCurrent, finish = finishPointer)
            } finally { Arrays.fill(bytes, 0) }
            rejectBackupRecoveryFiles()
            if (readConfig(createKey = false, backupRead = true, canonical = true) != next) fail("POCKET_STORAGE_FAILED")
            requireRestoredSlot(name, aad, archive)
            requireCurrent()
            mapOf("ok" to true, "revision" to next.revision, "version" to next.historyVersion)
        }
    }

    private fun readConfig(createKey: Boolean = true, backupRead: Boolean = false, canonical: Boolean = false): Config {
        val bytes = readEncrypted(CONFIG_NAME, CONFIG_AAD, createKey = createKey, backupRead = backupRead)
            ?: if (backupRead) fail("POCKET_STORAGE_FAILED") else return Config()
        try {
            val j = JSONObject(String(bytes, StandardCharsets.UTF_8))
            if (backupRead) {
                val keys = setOf("provider", "endpoint", "model", "key", "revision", "history", "recall", "initiative",
                    "historyVersion", "emptyHistoryValid", "historySlot")
                if (j.keys().asSequence().toSet() != keys ||
                    listOf("provider", "endpoint", "model", "key", "revision").any { j.opt(it) !is String } ||
                    listOf("history", "recall", "initiative", "emptyHistoryValid").any { j.opt(it) !is Boolean } ||
                    j.opt("historyVersion") !is Int || j.opt("historySlot") !is Int) fail("POCKET_STORAGE_FAILED")
            }
            val c = Config(j.optString("provider"), j.optString("endpoint"), j.optString("model"), j.optString("key"),
                strictString(j, "revision"), j.optBoolean("history"), j.optBoolean("recall"), j.optBoolean("initiative"),
                j.optInt("historyVersion", 0).also { if (it < 0) fail("POCKET_STORAGE_FAILED") },
                j.optBoolean("emptyHistoryValid", true), j.optInt("historySlot", 0).also { if (it !in 0..1) fail("POCKET_STORAGE_FAILED") })
            if (canonical) {
                // Pocket's own writer emits this exact shape. Refuse duplicate
                // fields, noncanonical UTF-8 or trailing data JSONObject ignores.
                val encoded = configBytes(c)
                try { if (!Arrays.equals(encoded, bytes)) fail("POCKET_STORAGE_FAILED") }
                finally { Arrays.fill(encoded, 0) }
            }
            return c
        } catch (_: Exception) { fail("POCKET_STORAGE_FAILED") }
        finally { Arrays.fill(bytes, 0) }
    }
    private fun writeConfig(c: Config) {
        draftConfigGeneration++
        // All config mutations already hold sharedLock. Invalidate only the photo
        // reservation when a revision changes, including after its network phase
        // but before its result has been accepted on the Flutter channel.
        val photo = photoChat
        if (photo != null && photo.revision != null && photo.revision != c.revision) {
            cancelled.add(photo.id)
            active[photo.id]?.disconnect()
        }
        val bytes = configBytes(c)
        try {
            // Invalidate draft workers before the authority switch, including
            // writes whose completion cannot be confirmed by read-back.
            draftConfigGeneration++
            writeEncrypted(CONFIG_NAME, CONFIG_AAD, bytes)
            requireConfig(c)
        } finally { Arrays.fill(bytes, 0) }
    }
    private fun configBytes(c: Config): ByteArray {
        val bytes = JSONObject().put("provider", c.provider).put("endpoint", c.endpoint).put("model", c.model)
            .put("key", c.key).put("revision", c.revision).put("history", c.history).put("recall", c.recall)
            .put("initiative", c.initiative).put("historyVersion", c.historyVersion).put("emptyHistoryValid", c.emptyHistoryValid)
            .put("historySlot", c.historySlot).toString().toByteArray(StandardCharsets.UTF_8)
        if (bytes.size > MAX_KEY * 2) { Arrays.fill(bytes, 0); fail("POCKET_TOO_LARGE") }
        return bytes
    }
    private fun requireConfig(expected: Config) {
        if (readConfig() != expected) fail("POCKET_STORAGE_FAILED")
    }
    private fun readEncrypted(name: String, aad: ByteArray, createKey: Boolean = true, backupRead: Boolean = false): ByteArray? {
        val maxBlob = if (name == HISTORY_SLOT_0 || name == HISTORY_SLOT_1) MAX_HISTORY + 1024 else MAX_KEY * 4
        val blob = try {
            (if (backupRead) java.io.FileInputStream(java.io.File(activity.noBackupFilesDir, name))
             else atomic(name).openRead()).use { input ->
                val out = ByteArrayOutputStream(); val buf = ByteArray(8192)
                try {
                    while (true) {
                        val n = input.read(buf); if (n < 0) break
                        if (out.size() + n > maxBlob) fail("POCKET_STORAGE_FAILED")
                        out.write(buf, 0, n)
                    }
                    out.toByteArray()
                } finally { Arrays.fill(buf, 0) }
            }
        } catch (_: java.io.FileNotFoundException) { return null }
        try {
            if (blob.size < 30 || blob[0].toInt() != FORMAT) fail("POCKET_STORAGE_FAILED")
            val ivSize = blob[1].toInt() and 255; if (ivSize != 12 || blob.size < 2 + ivSize + 16) fail("POCKET_STORAGE_FAILED")
            val cipher = Cipher.getInstance(CIPHER); cipher.init(Cipher.DECRYPT_MODE, key(createKey && !backupRead), GCMParameterSpec(TAG_BITS, blob, 2, ivSize)); cipher.updateAAD(aad)
            val plain = cipher.doFinal(blob, 2 + ivSize, blob.size - 2 - ivSize)
            if ((name == HISTORY_SLOT_0 || name == HISTORY_SLOT_1) && plain.size > MAX_HISTORY) { Arrays.fill(plain, 0); fail("POCKET_STORAGE_FAILED") }
            if (name == CONFIG_NAME && plain.size > MAX_KEY * 2) { Arrays.fill(plain, 0); fail("POCKET_STORAGE_FAILED") }
            return plain
        } finally { Arrays.fill(blob, 0) }
    }
    private fun writeEncrypted(name: String, aad: ByteArray, plain: ByteArray) {
        val cipher = Cipher.getInstance(CIPHER); cipher.init(Cipher.ENCRYPT_MODE, key()); cipher.updateAAD(aad)
        val encrypted = cipher.doFinal(plain)
        val blob = byteArrayOf(FORMAT.toByte(), cipher.iv.size.toByte()) + cipher.iv + encrypted
        try { val file = atomic(name); val out = file.startWrite(); try { out.write(blob); file.finishWrite(out) } catch (e: Exception) { file.failWrite(out); throw e } }
        finally { Arrays.fill(encrypted, 0); Arrays.fill(blob, 0) }
    }

    private fun writeRestoreEncrypted(
        name: String, aad: ByteArray, plain: ByteArray, beforeWrite: () -> Unit, finish: (() -> Unit) -> Unit,
    ) {
        // AndroidX uses .new + rename even on Android releases whose platform
        // AtomicFile still uses base -> .bak promotion during startWrite().
        val file = androidx.core.util.AtomicFile(java.io.File(activity.noBackupFilesDir, name))
        val cipher = Cipher.getInstance(CIPHER); cipher.init(Cipher.ENCRYPT_MODE, key(create = false)); cipher.updateAAD(aad)
        val encrypted = cipher.doFinal(plain)
        try {
            rejectBackupRecoveryFiles()
            beforeWrite()
            val out = file.startWrite()
            var finishAttempted = false
            try {
                val iv = cipher.iv
                out.write(FORMAT); out.write(iv.size); out.write(iv); out.write(encrypted)
                out.fd.sync() // AtomicFile.finishWrite may log rather than throw on failed sync.
                finish { finishAttempted = true; file.finishWrite(out) }
            } finally {
                // Only clean our uncommitted staging file. After attempting the
                // rename, never roll the pointer back or retry it.
                if (!finishAttempted) file.failWrite(out)
            }
        } finally { Arrays.fill(encrypted, 0) }
    }
    private fun key(create: Boolean = true): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(KEY_ALIAS, null) as? SecretKey)?.let { return it }
        if (!create) fail("POCKET_STORAGE_FAILED")
        val generator = KeyGenerator.getInstance("AES", "AndroidKeyStore")
        generator.init(KeyGenParameterSpec.Builder(KEY_ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256).setRandomizedEncryptionRequired(true).build())
        return generator.generateKey()
    }
    private fun atomic(name: String) = AtomicFile(java.io.File(activity.noBackupFilesDir, name))
    private fun slotName(slot: Int): String = when (slot) { 0 -> HISTORY_SLOT_0; 1 -> HISTORY_SLOT_1; else -> fail("POCKET_STORAGE_FAILED") }
    private fun deleteSlot(name: String) { try { atomic(name).delete() } catch (_: Exception) { /* stale slot remains unusable under current AAD */ } }
    private fun validateEndpoint(value: String) {
        try {
            val u = URL(value)
            val path = u.path ?: ""
            if (u.protocol != "https" || u.host.isBlank() || u.userInfo != null || u.ref != null || u.query != null ||
                u.port !in -1..65535 || value.length > 4096 || u.toExternalForm() != value ||
                !(path.endsWith("/chat/completions") || path.endsWith("/chat/completions/"))) fail("POCKET_INVALID")
        } catch (_: PocketError) { throw PocketError("POCKET_INVALID") } catch (_: Exception) { fail("POCKET_INVALID") }
    }
    private fun exact(value: Any?, vararg keys: String): Map<*, *> {
        val m = value as? Map<*, *> ?: fail("POCKET_INVALID")
        if (m.keys != keys.toSet()) fail("POCKET_INVALID")
        return m
    }
    private fun field(value: Any?, max: Int): String { val s = value as? String ?: fail("POCKET_INVALID"); if (s.length > max) fail("POCKET_INVALID"); return s }
    private fun strictString(j: JSONObject, name: String): String {
        if (!j.has(name) || j.isNull(name)) fail("POCKET_STORAGE_FAILED")
        return j.get(name) as? String ?: fail("POCKET_STORAGE_FAILED")
    }
    private fun requireText(s: String) { if (s.isBlank() || s.any { it.isISOControl() }) fail("POCKET_INVALID") }
    private fun revision(value: Any?, c: Config) { if (value != c.revision) fail("POCKET_STALE") }
    private fun boundedId(value: Any?): String { val id = value as? String ?: fail("POCKET_INVALID"); if (id.length !in 1..128 || id.any { it.isISOControl() }) fail("POCKET_INVALID"); return id }
    private fun requireOwner() { if (closed || activePocket !== this) fail("POCKET_UNAVAILABLE") }
    private fun abortConnections() { active.values.forEach { it.disconnect() }; active.clear() }
    fun cancelActive() {
        cancelled.addAll(pendingChatIds)
        abortConnections()
        synchronized(sharedLock) { cancelProbeLocked() }
    }
    private fun fail(code: String): Nothing = throw PocketError(code)
    private class PocketError(val code: String) : Exception()
}

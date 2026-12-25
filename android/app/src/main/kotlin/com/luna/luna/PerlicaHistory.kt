package com.luna.luna

import android.app.Activity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.nio.charset.StandardCharsets
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import java.util.Arrays

/** Opt-in, app-local encrypted history for the Perlica computer companion. */
internal class PerlicaHistory(
    private val activity: Activity,
    private val tasks: LunaChannelTasks,
) {
    companion object {
        private const val CHANNEL = "com.luna.luna/perlica_history"
        private const val KEY_ALIAS = "luna_perlica_history_v1"
        private const val FILE_NAME = "perlica_history_v1.bin"
        private const val FORMAT_VERSION = 1
        private const val GCM_TAG_BITS = 128
        private const val MAX_ENTRIES = 100
        private const val MAX_PLAINTEXT_BYTES = 512 * 1024
        private const val MAX_TEXT_BYTES = 128 * 1024
        private const val CIPHER = "AES/GCM/NoPadding"
        private val AAD = "com.luna.luna/perlica_history:v1".toByteArray(StandardCharsets.US_ASCII)
    }

    private val lock = Any()
    private var channel: MethodChannel? = null

    fun configure(engine: FlutterEngine) {
        val methodChannel = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL)
        channel = methodChannel
        methodChannel.setMethodCallHandler { call, result ->
            tasks.executeIo(tasks.vaultExecutor) {
                try {
                    val value = synchronized(lock) { handle(call) }
                    tasks.postSuccess(result, value)
                } catch (error: PerlicaHistoryException) {
                    tasks.postError(result, error.code, error.message ?: error.code)
                } catch (_: javax.crypto.AEADBadTagException) {
                    // Never delete or reset a ciphertext that failed authentication.
                    tasks.postError(result, "HISTORY_AUTH_FAILED", "Encrypted history authentication failed.")
                } catch (_: Exception) {
                    tasks.postError(result, "HISTORY_STORAGE_FAILED", "Encrypted history storage failed.")
                }
            }
        }
    }

    fun close() {
        channel?.setMethodCallHandler(null)
        channel = null
    }

    private fun handle(call: MethodCall): Any = when (call.method) {
        "getStatus" -> {
            val state = readStateOrDefault()
            mapOf(
                "enabled" to state.enabled,
                "consented" to state.consented,
                "count" to state.entries.length(),
                "latestAtMs" to if (state.entries.length() == 0) null else
                    state.entries.getJSONObject(state.entries.length() - 1).getLong("atMs"),
            )
        }
        "loadEntries" -> {
            val state = readStateOrDefault()
            if (!state.consented) throw PerlicaHistoryException("HISTORY_NOT_CONSENTED", "History is not enabled by consent.")
            val out = ArrayList<Map<String, Any>>(state.entries.length())
            for (i in 0 until state.entries.length()) {
                val row = state.entries.getJSONObject(i)
                out += mapOf(
                    "atMs" to row.getLong("atMs"),
                    "userText" to row.getString("userText"),
                    "assistantText" to row.getString("assistantText"),
                )
            }
            out
        }
        "setEnabled" -> {
            val enabled = call.argument<Boolean>("enabled") ?: false
            val exactConsent = call.argument<Boolean>("exactConsent") ?: false
            val current = readStateOrDefault()
            if (enabled && !exactConsent) {
                throw PerlicaHistoryException("CONSENT_REQUIRED", "Exact history consent is required.")
            }
            current.enabled = enabled
            if (enabled) current.consented = true
            writeState(current)
            true
        }
        "saveSuccessfulPair" -> {
            val state = readStateOrDefault()
            val user = requiredText(call, "userText")
            val assistant = requiredText(call, "assistantText")
            val ordinary = call.argument<Boolean>("ordinaryText") == true
            val known = call.argument<Boolean>("resultKnown") == true
            val forbidden = listOf("isSynthetic", "isEphemeral", "isOption", "isQuote", "isPreview", "isToken")
                .any { call.argument<Boolean>(it) == true }
            if (!state.enabled || !state.consented || !ordinary || !known || forbidden) return false
            val atMs = System.currentTimeMillis()
            val entry = JSONObject().apply {
                put("atMs", atMs)
                put("userText", user)
                put("assistantText", assistant)
            }
            state.entries.put(entry)
            trimEntries(state.entries)
            writeState(state)
            true
        }
        "clear" -> {
            val file = historyFile()
            if (file.exists() && !file.delete()) throw PerlicaHistoryException("HISTORY_CLEAR_FAILED", "Unable to clear history.")
            true
        }
        else -> throw PerlicaHistoryException("NOT_IMPLEMENTED", "Unknown history method.")
    }

    private fun requiredText(call: MethodCall, name: String): String {
        val value = call.argument<String>(name)?.trim()
            ?: throw PerlicaHistoryException("INVALID_ARGS", "Missing $name.")
        val bytes = value.toByteArray(StandardCharsets.UTF_8)
        if (value.isEmpty() || bytes.size > MAX_TEXT_BYTES) {
            Arrays.fill(bytes, 0.toByte())
            throw PerlicaHistoryException("INVALID_ARGS", "$name is empty or too large.")
        }
        Arrays.fill(bytes, 0.toByte())
        return value
    }

    private data class State(var enabled: Boolean, var consented: Boolean, val entries: JSONArray)

    private fun readStateOrDefault(): State {
        val file = historyFile()
        if (!file.isFile) return State(false, false, JSONArray())
        val blob = file.readBytes()
        if (blob.size < 3) throw PerlicaHistoryException("HISTORY_CORRUPT", "Invalid encrypted history file.")
        val version = blob[0].toInt() and 0xff
        val ivLength = blob[1].toInt() and 0xff
        if (version != FORMAT_VERSION || ivLength < 12 || blob.size <= 2 + ivLength + GCM_TAG_BITS / 8) {
            throw PerlicaHistoryException("HISTORY_CORRUPT", "Unsupported encrypted history file.")
        }
        val cipher = Cipher.getInstance(CIPHER)
        cipher.init(Cipher.DECRYPT_MODE, loadKey(), GCMParameterSpec(GCM_TAG_BITS, blob, 2, ivLength))
        cipher.updateAAD(AAD)
        val plain = cipher.doFinal(blob, 2 + ivLength, blob.size - 2 - ivLength)
        return try {
            val root = JSONObject(String(plain, StandardCharsets.UTF_8))
            if (root.getInt("version") != FORMAT_VERSION) throw PerlicaHistoryException("HISTORY_CORRUPT", "Unsupported history version.")
            val entries = root.getJSONArray("entries")
            validateEntries(entries)
            State(root.getBoolean("enabled"), root.getBoolean("consented"), entries)
        } finally {
            Arrays.fill(plain, 0.toByte())
        }
    }

    private fun validateEntries(entries: JSONArray) {
        if (entries.length() > MAX_ENTRIES) throw PerlicaHistoryException("HISTORY_CORRUPT", "History entry limit exceeded.")
        for (i in 0 until entries.length()) {
            val row = entries.getJSONObject(i)
            if (!row.has("atMs") || row.getLong("atMs") < 0L) throw PerlicaHistoryException("HISTORY_CORRUPT", "Invalid history timestamp.")
            requiredUtf8(row.getString("userText"))
            requiredUtf8(row.getString("assistantText"))
        }
    }

    private fun requiredUtf8(value: String) {
        if (value.isBlank() || value.toByteArray(StandardCharsets.UTF_8).size > MAX_TEXT_BYTES) {
            throw PerlicaHistoryException("HISTORY_CORRUPT", "Invalid history text.")
        }
    }

    private fun trimEntries(entries: JSONArray) {
        while (entries.length() > MAX_ENTRIES || stateBytes(entries) > MAX_PLAINTEXT_BYTES) entries.remove(0)
    }

    private fun stateBytes(entries: JSONArray): Int =
        JSONObject().put("version", FORMAT_VERSION).put("enabled", true).put("consented", true)
            .put("entries", entries).toString().toByteArray(StandardCharsets.UTF_8).size

    private fun writeState(state: State) {
        trimEntries(state.entries)
        val plain = JSONObject().put("version", FORMAT_VERSION).put("enabled", state.enabled)
            .put("consented", state.consented).put("entries", state.entries)
            .toString().toByteArray(StandardCharsets.UTF_8)
        if (plain.size > MAX_PLAINTEXT_BYTES) throw PerlicaHistoryException("HISTORY_ENTRY_TOO_LARGE", "History entry exceeds storage limit.")
        val cipher = Cipher.getInstance(CIPHER)
        cipher.init(Cipher.ENCRYPT_MODE, loadOrCreateKey())
        cipher.updateAAD(AAD)
        val encrypted = cipher.doFinal(plain)
        Arrays.fill(plain, 0.toByte())
        val blob = byteArrayOf(FORMAT_VERSION.toByte(), cipher.iv.size.toByte()) + cipher.iv + encrypted
        val target = historyFile()
        val temp = File.createTempFile("${FILE_NAME}.", ".tmp", target.parentFile)
        try {
            FileOutputStream(temp).use { out -> out.write(blob); out.flush(); out.fd.sync() }
            if (!temp.renameTo(target)) throw PerlicaHistoryException("HISTORY_WRITE_FAILED", "Unable to atomically write history.")
        } finally { temp.delete(); Arrays.fill(blob, 0.toByte()) }
    }

    private fun historyFile() = File(activity.noBackupFilesDir, FILE_NAME)
    private fun loadKey(): SecretKey = keyStore().getKey(KEY_ALIAS, null) as? SecretKey
        ?: throw PerlicaHistoryException("HISTORY_KEY_MISSING", "History encryption key is missing.")
    private fun loadOrCreateKey(): SecretKey {
        loadKeyOrNull()?.let { return it }
        val generator = KeyGenerator.getInstance("AES", "AndroidKeyStore")
        generator.init(android.security.keystore.KeyGenParameterSpec.Builder(
            KEY_ALIAS, android.security.keystore.KeyProperties.PURPOSE_ENCRYPT or android.security.keystore.KeyProperties.PURPOSE_DECRYPT,
        ).setBlockModes(android.security.keystore.KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(android.security.keystore.KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256).setRandomizedEncryptionRequired(true).build())
        return generator.generateKey()
    }
    private fun loadKeyOrNull(): SecretKey? = keyStore().getKey(KEY_ALIAS, null) as? SecretKey
    private fun keyStore(): KeyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
}

private class PerlicaHistoryException(val code: String, message: String) : Exception(message)

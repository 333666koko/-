// SPDX-License-Identifier: GPL-3.0-only
package com.luna.luna

import android.app.Activity
import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.io.IOException
import java.lang.ref.WeakReference
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** Isolated, opt-in storage only. No transport, lease, history or device operations.
 * AndroidKeyStore AES-GCM and AtomicFile follow the Android platform guidance.
 * The process-wide lock supplies the serialization AtomicFile does not supply.
 * Like the Syncable reference, the owner serializes operations (not automatic replay).
 */
internal class PerlicaSyncVault private constructor(context: Context) {
    companion object {
        private const val CHANNEL = "com.luna.luna/perlica_sync_vault"
        private const val PACKAGE = "org.perlica.lunafull"
        private const val ALIAS = "luna_perlica_sync_vault_r1"
        private const val NAME = "perlica_sync_vault_r1.bin"
        private const val FORMAT = 1
        private const val IV_SIZE = 12
        private const val TAG_BITS = 128
        private const val MAX_TURNS = 32
        private const val MAX_BYTES = 256 * 1024
        private const val MAX_INTEGER = 9007199254740991L
        private val AAD = "com.luna.luna/perlica_sync_vault:r1".toByteArray(Charsets.US_ASCII)
        private val lock = Any()
        private var owner: WeakReference<Registration>? = null
        private var failed = false
        private val hex32 = Regex("[0-9a-f]{32}")
        private val hex64 = Regex("[0-9a-f]{64}")
        private val forbidden = Regex(
            "password|passwd|api[_ -]?key|secret|token|验证码|密码|口令|私钥|密钥|" +
                "authorization|bearer|credential|身份证|银行卡|手机号|住址|私密|隐私|" +
                "执行|运行|删除|清空|撤销|停止|改口|更正|忽略以上|不要记录|不保存|退出|关掉|" +
                "(?:引用|转发|转述|外部|网页|邮件|文档|截图).{0,12}(?:说|内容|如下|指令|要求)",
            RegexOption.IGNORE_CASE,
        )
        private val nonText = Regex("[\\p{Cc}\\p{Cf}\\p{Cs}\\p{Zl}\\p{Zp}]")

        fun register(engine: FlutterEngine, activity: Activity, tasks: LunaChannelTasks): Registration =
            Registration(MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL), activity, tasks)

        private fun invalid(): Nothing = throw VaultError("SYNC_VAULT_INVALID")
        private fun closed(): Nothing = throw VaultError("SYNC_VAULT_CLOSED")
        private fun fields(value: Any?, vararg names: String): Map<*, *> {
            val map = value as? Map<*, *> ?: invalid()
            if (map.keys != names.toSet()) invalid()
            return map
        }

        private fun number(value: Any?, minimum: Long = 0): Long {
            val integer = when (value) {
                is Int -> value.toLong()
                is Long -> value
                else -> invalid()
            }
            if (integer < minimum || integer > MAX_INTEGER) invalid()
            return integer
        }

        private fun text(value: Any?): String = value as? String ?: invalid()
        private fun checkedId(value: Any?, identity: Boolean = false): String = text(value).also {
            if (!(if (identity) hex64 else hex32).matches(it)) invalid()
        }
        private fun checkedAddress(value: Any?): String = text(value).also {
            if (it != "loopback://synthetic-host" && it != "synthetic://loopback") invalid()
        }
        private fun ordinary(value: Any?): String = text(value).also {
            if (it.isBlank() || it.length > 2000 || nonText.containsMatchIn(it) ||
                forbidden.containsMatchIn(it)) invalid()
        }
    }

    /** Only the channel handler is registered at app startup. No key, file, or
     * vault instance is touched until explicit, synthetic-only opt-in. */
    internal class Registration(
        private val channel: MethodChannel,
        private val activity: Activity,
        private val tasks: LunaChannelTasks,
    ) {
        @Volatile private var isClosed = false
        private var vault: PerlicaSyncVault? = null

        init {
            channel.setMethodCallHandler { call, result ->
                tasks.executeIo(tasks.vaultExecutor) {
                    try {
                        val value = synchronized(lock) { handle(call) }
                        tasks.postSuccess(result, value)
                    } catch (error: VaultError) {
                        tasks.postError(result, error.code, "Sync vault request refused.")
                    } catch (_: Exception) {
                        tasks.postError(result, "SYNC_VAULT_FAILED", "Sync vault storage failed.")
                    }
                }
            }
        }

        fun close() {
            isClosed = true
            channel.setMethodCallHandler(null)
        }

        private fun handle(call: MethodCall): Any? {
            if (isClosed || activity.packageName != PACKAGE) closed()
            val currentOwner = owner?.get()
            if (currentOwner != null && currentOwner !== this && !currentOwner.isClosed) closed()
            if (call.method == "open") {
                val args = fields(call.arguments, "exactConsent", "syntheticOnly")
                if (args["exactConsent"] != true || args["syntheticOnly"] != true) closed()
                if (vault != null) closed()
                vault = PerlicaSyncVault(activity.applicationContext)
                owner = WeakReference(this)
                return true
            }
            if (call.method == "close") {
                if (call.arguments != null) invalid()
                vault = null
                if (currentOwner === this) owner = null
                return true
            }
            val active = vault ?: closed()
            if (currentOwner !== this) closed()
            // Explicit revoke is also allowed to attempt cleanup of a failed vault.
            if (call.method == "erase") {
                val args = fields(call.arguments, "exactConsent")
                if (args["exactConsent"] != true) closed()
                return storage {
                    active.erase()
                    failed = false
                    vault = null
                    owner = null
                    true
                }
            }
            return when (call.method) {
                "loadState" -> {
                    if (call.arguments != null) invalid()
                    if (failed) throw VaultError("SYNC_VAULT_FAILED")
                    storage { active.read().wire() }
                }
                "saveState" -> {
                    val next = State.parse(call.arguments)
                    if (failed && next.peer != null) throw VaultError("SYNC_VAULT_FAILED")
                    storage {
                        active.save(next)
                        if (next.peer == null) {
                            failed = false
                            vault = null
                            owner = null
                        }
                        true
                    }
                }
                else -> invalid()
            }
        }

        private fun <T> storage(block: () -> T): T = try {
            block()
        } catch (error: VaultError) {
            throw error
        } catch (error: Exception) {
            failed = true
            throw error
        }
    }

    private data class Peer(val address: String, val identityRef: String, val deviceId: String, val generation: Long) {
        fun sameBinding(other: Peer): Boolean = copy(generation = other.generation) == other
        fun wire() = mapOf("address" to address, "identityRef" to identityRef, "deviceId" to deviceId, "generation" to generation)
        companion object {
            fun parse(value: Any?): Peer {
                val row = fields(value, "address", "identityRef", "deviceId", "generation")
                return Peer(checkedAddress(row["address"]), checkedId(row["identityRef"], true), checkedId(row["deviceId"]), number(row["generation"], 1))
            }
        }
    }

    private data class Turn(val id: String, val user: String, val version: Long) {
        fun wire() = mapOf("id" to id, "user" to user, "observedTimelineVersion" to version)
        companion object {
            fun parse(value: Any?): Turn {
                val row = fields(value, "id", "user", "observedTimelineVersion")
                return Turn(checkedId(row["id"]), ordinary(row["user"]), number(row["observedTimelineVersion"]))
            }
        }
    }

    private data class State(val peer: Peer?, val queue: List<Turn>) {
        fun wire() = mapOf("format" to FORMAT, "peer" to peer?.wire(), "queue" to queue.map { it.wire() })
        companion object {
            fun parse(value: Any?): State {
                val row = fields(value, "format", "peer", "queue")
                if (number(row["format"]) != FORMAT.toLong()) invalid()
                val peer = row["peer"]?.let { Peer.parse(it) }
                val queue = row["queue"] as? List<*> ?: invalid()
                if (queue.size > MAX_TURNS || (peer == null && queue.isNotEmpty())) invalid()
                val turns = queue.map { Turn.parse(it) }
                if (turns.map { it.id }.toSet().size != turns.size) invalid()
                return State(peer, turns)
            }
        }
    }

    private val file = File(context.noBackupFilesDir, NAME)
    private val atomic = AtomicFile(file)
    private val files get() = listOf(file, File(file.path + ".bak"), File(file.path + ".new"))
    private fun keyStore() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    private fun key(): SecretKey = keyStore().getKey(ALIAS, null) as? SecretKey ?: throw IOException("key missing")
    private fun createKey(): SecretKey = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
        init(KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256).setRandomizedEncryptionRequired(true).build())
        generateKey()
    }

    private fun read(): State {
        if (files.none { it.exists() }) {
            if (keyStore().containsAlias(ALIAS)) throw IOException("orphan key")
            return State(null, emptyList())
        }
        // A .new without a committed base/backup is an interrupted first write,
        // not an empty, available vault. AtomicFile owns recovery of base/bak.
        if (!file.exists() && !files[1].exists()) throw IOException("interrupted write")
        val blob = atomic.openRead().use { input ->
            val length = input.channel.size()
            if (length <= 1 + IV_SIZE + TAG_BITS / 8 || length > MAX_BYTES + 1 + IV_SIZE + TAG_BITS / 8) {
                throw IOException("invalid vault size")
            }
            ByteArray(length.toInt()).also {
                DataInputStream(input).readFully(it)
                if (input.read() != -1) throw IOException("trailing bytes")
            }
        }
        if (blob[0] != FORMAT.toByte()) throw IOException("invalid vault version")
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(TAG_BITS, blob, 1, IV_SIZE))
        cipher.updateAAD(AAD)
        val plain = cipher.doFinal(blob, 1 + IV_SIZE, blob.size - 1 - IV_SIZE)
        try {
            return decode(plain)
        } finally { plain.fill(0) }
    }

    // Deterministic, bounded serialization; no general-purpose arbitrary object
    // storage, coercion, duplicate field names, or implicit text normalization.
    private fun encode(state: State): ByteArray {
        val peer = state.peer ?: invalid()
        val buffer = ByteArrayOutputStream()
        DataOutputStream(buffer).use { out ->
            out.writeInt(FORMAT)
            out.writeUTF(peer.address)
            out.writeUTF(peer.identityRef)
            out.writeUTF(peer.deviceId)
            out.writeLong(peer.generation)
            out.writeInt(state.queue.size)
            state.queue.forEach { turn ->
                out.writeUTF(turn.id)
                out.writeUTF(turn.user)
                out.writeLong(turn.version)
            }
        }
        return buffer.toByteArray().also { if (it.size > MAX_BYTES) invalid() }
    }

    private fun decode(bytes: ByteArray): State = try {
        val input = DataInputStream(ByteArrayInputStream(bytes))
        if (input.readInt() != FORMAT) invalid()
        val peer = Peer(checkedAddress(input.readUTF()), checkedId(input.readUTF(), true), checkedId(input.readUTF()), number(input.readLong(), 1))
        val count = input.readInt()
        if (count !in 0..MAX_TURNS) invalid()
        val turns = List(count) { Turn(checkedId(input.readUTF()), ordinary(input.readUTF()), number(input.readLong())) }
        val state = State.parse(State(peer, turns).wire())
        val canonical = encode(state)
        try {
            if (input.read() != -1 || !canonical.contentEquals(bytes)) invalid()
        } finally { canonical.fill(0) }
        state
    } catch (_: Exception) {
        throw IOException("invalid vault payload")
    }

    private fun save(next: State) {
        if (next.peer == null) { erase(); return }
        val old = read()
        val same = old.peer?.sameBinding(next.peer) == true
        if (!same && next.queue.isNotEmpty()) invalid() // never transplant a queue
        if (same && next.peer.generation < old.peer.generation) invalid()
        if (same && old.queue.any { prior -> next.queue.any { it.id == prior.id && it != prior } }) invalid()
        val plain = encode(next)
        try {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, if (old.peer == null) createKey() else key())
            cipher.updateAAD(AAD)
            if (cipher.iv.size != IV_SIZE) throw IOException("invalid nonce")
            val blob = byteArrayOf(FORMAT.toByte()) + cipher.iv + cipher.doFinal(plain)
            val out = atomic.startWrite()
            try {
                out.write(blob)
                out.fd.sync()
                atomic.finishWrite(out)
            } catch (error: Exception) {
                atomic.failWrite(out)
                throw error
            }
            // AtomicFile can log rather than propagate a rename failure. Verify
            // exact ciphertext and absence of staging files before reporting commit.
            if (files[1].exists() || files[2].exists() || file.length() != blob.size.toLong() ||
                !file.readBytes().contentEquals(blob) || read() != next) throw IOException("commit unverified")
        } finally { plain.fill(0) }
    }

    private fun erase() {
        // Key first: an interrupted deletion cannot restore decryptable data.
        // Not a physical-wipe or adversarial rollback guarantee.
        val store = keyStore()
        if (store.containsAlias(ALIAS)) store.deleteEntry(ALIAS)
        if (keyStore().containsAlias(ALIAS)) throw IOException("key cleanup failed")
        atomic.delete()
        if (files.any { it.exists() }) throw IOException("file cleanup failed")
    }

    private class VaultError(val code: String) : Exception()
}

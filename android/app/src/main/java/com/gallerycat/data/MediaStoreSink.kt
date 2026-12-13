package com.gallerycat.data

import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.os.Environment
import android.os.StatFs
import android.provider.MediaStore
import com.gallerycat.core.ContentHasher
import com.gallerycat.core.HashMismatchException
import com.gallerycat.core.IncomingMeta
import com.gallerycat.core.PartStore
import com.gallerycat.core.SpaceException
import com.gallerycat.core.toHex
import java.io.IOException
import java.io.OutputStream
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * 接收端分块落盘：直接写进 MediaStore 的 pending 条目（系统相册可见，无需二次拷贝）。
 * 续传偏移取自 pending 文件的实际长度，因此进程被杀、断网、切后台都能接上。
 * 指纹（crc32 + crc32c + size）在写入过程中流式累计，落库前必须一致。
 */
class MediaStoreSink(
    private val context: Context,
    private val index: AndroidIndex
) : PartStore {

    private class OpenPart(
        val uri: Uri,
        val name: String,
        val expectedSize: Long,
        var written: Long,
        val hasher: ContentHasher,
        val out: OutputStream
    )

    private val resolver = context.contentResolver
    private val parts = HashMap<String, OpenPart>()
    private val lock = Any()

    @Synchronized
    override fun begin(id: ByteArray, size: Long, meta: IncomingMeta): Long {
        val hex = id.toHex()
        parts[hex]?.let { return it.written }

        // 1) 上次中断留下的半成品？
        val existing = findJournal(hex)
        if (existing != null) {
            val uri = Uri.parse(existing.first)
            if (pendingExists(uri)) {
                val resumed = runCatching {
                    val onDisk = statSize(uri)
                    val hasher = ContentHasher()
                    primeHasher(uri, onDisk, hasher)
                    val out = resolver.openOutputStream(uri, "wa")
                        ?: throw IOException("无法续写 pending 条目")
                    parts[hex] = OpenPart(uri, existing.second, size, onDisk, hasher, out)
                    onDisk
                }.getOrNull()
                if (resumed != null) return resumed
            }
            // 半成品已被系统回收或被清理：丢弃 journal，重新开始，避免永久卡死
            deleteJournal(hex)
            runCatching { resolver.delete(uri, null, null) }
        }

        // 2) 全新文件
        if (freeBytes() < size + RESERVE_BYTES) {
            throw SpaceException("剩余空间不足（需 ${size + RESERVE_BYTES} 字节）")
        }
        val day = SimpleDateFormat("yyyyMMdd", Locale.US).format(
            Date(if (meta.captured > 0) meta.captured else System.currentTimeMillis())
        )
        val rel = "Pictures/GalleryCAT/${sanitize(meta.device)}/$day"
        val isVideo = isVideoMime(meta.mime, meta.name)
        val collection = if (isVideo) {
            MediaStore.Video.Media.EXTERNAL_CONTENT_URI
        } else {
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        }
        val displayName = safeFileName(meta.name, id, isVideo)
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, displayName)
            put(MediaStore.MediaColumns.MIME_TYPE, normalizeMime(meta.mime, isVideo))
            put(MediaStore.MediaColumns.RELATIVE_PATH, rel)
            put(MediaStore.MediaColumns.IS_PENDING, 1)
            put(MediaStore.MediaColumns.DATE_MODIFIED, System.currentTimeMillis() / 1000)
            if (meta.captured > 0) put("datetaken", meta.captured)
        }
        val uri = resolver.insert(collection, values) ?: throw IOException("MediaStore 插入失败")

        val out = resolver.openOutputStream(uri, "w") ?: run {
            runCatching { resolver.delete(uri, null, null) }
            throw IOException("无法打开写入流")
        }
        saveJournal(hex, size, uri.toString(), displayName, meta.mime, meta.captured, meta.device)
        parts[hex] = OpenPart(uri, displayName, size, 0L, ContentHasher(), out)
        return 0L
    }

    override fun write(id: ByteArray, offset: Long, data: ByteArray, off: Int, len: Int) {
        val hex = id.toHex()
        val part = parts[hex] ?: throw IOException("无进行中的写入: $hex")
        if (offset != part.written) throw IOException("写入偏移不符: $offset != ${part.written}")
        part.out.write(data, off, len)
        part.hasher.update(data, off, len)
        part.written += len
    }

    override fun finish(id: ByteArray): String {
        val hex = id.toHex()
        val part = parts.remove(hex) ?: throw IOException("无进行中的写入: $hex")
        part.out.flush()
        part.out.close()

        val actual = part.hasher.finish()
        if (!actual.contentEquals(id)) {
            runCatching { resolver.delete(part.uri, null, null) }
            deleteJournal(hex)
            throw HashMismatchException(
                "内容指纹不匹配: 期望 ${hex.take(16)} 实际 ${actual.toHex().take(16)}"
            )
        }

        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.IS_PENDING, 0)
            put(MediaStore.MediaColumns.DATE_MODIFIED, System.currentTimeMillis() / 1000)
        }
        resolver.update(part.uri, values, null, null)
        deleteJournal(hex)
        return part.uri.toString()
    }

    override fun abort(id: ByteArray) {
        val hex = id.toHex()
        val part = parts.remove(hex)
        if (part != null) {
            runCatching { part.out.close() }
            runCatching { resolver.delete(part.uri, null, null) }
            deleteJournal(hex)
            return
        }
        val existing = findJournal(hex)
        if (existing != null) {
            runCatching { resolver.delete(Uri.parse(existing.first), null, null) }
            deleteJournal(hex)
        }
    }

    override fun freeBytes(): Long {
        return try {
            val stat = StatFs(Environment.getExternalStorageDirectory().absolutePath)
            stat.availableBytes
        } catch (e: Exception) {
            0L
        }
    }

    /** 清理超过 7 天仍残留的 pending 条目（防御性，正常由系统回收）。 */
    fun cleanupStale() {
        val db = index.helper.writableDatabase
        db.query("journal", arrayOf("id", "media_id", "updated_at"), null, null, null, null, null).use { c ->
            val stale = ArrayList<Pair<String, String>>()
            val now = System.currentTimeMillis()
            while (c.moveToNext()) {
                if (now - c.getLong(2) > 7L * 24 * 3600 * 1000) {
                    stale.add(c.getString(0) to c.getString(1))
                }
            }
            for ((hex, mediaId) in stale) {
                runCatching { resolver.delete(Uri.parse(mediaId), null, null) }
                db.delete("journal", "id=?", arrayOf(hex))
            }
        }
    }

    // ---- 内部 ----

    private fun pendingExists(uri: Uri): Boolean {
        return try {
            resolver.query(uri, arrayOf(MediaStore.MediaColumns._ID), null, null, null)
                ?.use { it.moveToFirst() } ?: false
        } catch (e: Exception) {
            false
        }
    }

    private fun statSize(uri: Uri): Long {        return try {
            resolver.openFileDescriptor(uri, "r")?.use { it.statSize } ?: 0L
        } catch (e: Exception) {
            0L
        }
    }

    private fun primeHasher(uri: Uri, bytes: Long, hasher: ContentHasher) {
        if (bytes <= 0) return
        resolver.openInputStream(uri)?.use { input ->
            val buf = ByteArray(64 * 1024)
            var remaining = bytes
            while (remaining > 0) {
                val n = input.read(buf, 0, minOf(buf.size.toLong(), remaining).toInt())
                if (n <= 0) break
                hasher.update(buf, 0, n)
                remaining -= n
            }
        }
    }

    private fun findJournal(hex: String): Pair<String, String>? {
        index.helper.readableDatabase.query(
            "journal", arrayOf("media_id", "name"), "id=?", arrayOf(hex), null, null, null
        ).use { c ->
            if (!c.moveToFirst()) return null
            return c.getString(0) to (c.getString(1) ?: "file")
        }
    }

    private fun saveJournal(
        hex: String,
        size: Long,
        mediaId: String,
        name: String,
        mime: String,
        captured: Long,
        device: String
    ) {
        val v = ContentValues().apply {
            put("id", hex)
            put("size", size)
            put("media_id", mediaId)
            put("name", name)
            put("mime", mime)
            put("captured", captured)
            put("device", device)
            put("updated_at", System.currentTimeMillis())
        }
        index.helper.writableDatabase.insertWithOnConflict(
            "journal", null, v, android.database.sqlite.SQLiteDatabase.CONFLICT_REPLACE
        )
    }

    private fun deleteJournal(hex: String) {
        index.helper.writableDatabase.delete("journal", "id=?", arrayOf(hex))
    }

    companion object {
        const val RESERVE_BYTES = 2L * 1024 * 1024 * 1024

        private val ILLEGAL = Regex("[\\\\/:*?\"<>|\\u0000-\\u001F]")

        fun sanitize(name: String): String {
            val cleaned = ILLEGAL.replace(name, "_").trim().trim('.')
            return if (cleaned.isEmpty()) "device" else cleaned.take(24)
        }

        fun isVideoMime(mime: String, name: String): Boolean {
            if (mime.startsWith("video/")) return true
            val ext = name.substringAfterLast('.', "").lowercase(Locale.US)
            return ext in setOf("mp4", "mov", "3gp", "m4v", "mkv", "webm", "avi")
        }

        fun normalizeMime(mime: String, isVideo: Boolean): String {
            if (mime.isNotEmpty() && mime != "application/octet-stream") return mime
            return if (isVideo) "video/mp4" else "image/jpeg"
        }

        fun safeFileName(name: String, id: ByteArray, isVideo: Boolean): String {
            var n = name.replace(ILLEGAL, "_").trim()
            if (n.isEmpty() || n == "." || n == "..") {
                n = "media_" + id.toHex().take(12)
            }
            if (n.length > 120) {
                val ext = n.substringAfterLast('.', "")
                n = if (ext.isEmpty()) n.take(120) else n.dropLast(ext.length + 1).take(100) + "." + ext
            }
            if (!n.contains('.')) n += if (isVideo) ".mp4" else ".jpg"
            return n
        }
    }
}

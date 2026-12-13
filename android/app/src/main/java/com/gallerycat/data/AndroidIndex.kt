package com.gallerycat.data

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import android.net.Uri
import android.provider.MediaStore
import com.gallerycat.core.ContentIndex
import com.gallerycat.core.IdCache
import com.gallerycat.core.toHex
import java.io.File

/**
 * SQLite 存储。三张表：
 *  - content：内容索引，去重的唯一事实源。id 为 16 字节指纹的 hex（32 字符）
 *  - outgoing：发送端的指纹缓存，按 (key,size,mtime) 失效
 *  - journal：接收中的半成品，记录 MediaStore 的 pending uri，用于崩溃后续传
 */
class DbHelper(context: Context) : SQLiteOpenHelper(context, "gcat.db", null, 4) {

    init {
        // 基线索引时每秒要写十几条记录，默认的 rollback journal 每次都 fsync，实测只有 ~13 条/秒。
        // WAL 把随机写变成顺序追加，明显降低写放大。
        setWriteAheadLoggingEnabled(true)
    }

    override fun onCreate(db: SQLiteDatabase) {
        db.execSQL(
            """CREATE TABLE IF NOT EXISTS content(
                id TEXT PRIMARY KEY,
                size INTEGER NOT NULL,
                media_id TEXT,
                path TEXT,
                captured INTEGER DEFAULT 0,
                origin TEXT,
                added_at INTEGER
            )"""
        )
        db.execSQL("CREATE INDEX IF NOT EXISTS idx_content_media ON content(media_id)")
        db.execSQL(
            """CREATE TABLE IF NOT EXISTS outgoing(
                key TEXT PRIMARY KEY,
                size INTEGER NOT NULL,
                mtime INTEGER NOT NULL,
                id TEXT,
                updated_at INTEGER
            )"""
        )
        db.execSQL(
            """CREATE TABLE IF NOT EXISTS journal(
                id TEXT PRIMARY KEY,
                size INTEGER NOT NULL,
                media_id TEXT NOT NULL,
                name TEXT,
                mime TEXT,
                captured INTEGER DEFAULT 0,
                device TEXT,
                updated_at INTEGER
            )"""
        )
    }

    override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) {
        // 索引可由基线扫描重建，升级直接重建结构
        db.execSQL("DROP TABLE IF EXISTS content")
        db.execSQL("DROP TABLE IF EXISTS outgoing")
        db.execSQL("DROP TABLE IF EXISTS journal")
        onCreate(db)
    }
}

class AndroidIndex(private val context: Context) : ContentIndex, IdCache {

    val helper = DbHelper(context)
    private val resolver = context.contentResolver

    fun rawCount(): Int {
        helper.readableDatabase.rawQuery("SELECT COUNT(*) FROM content", null).use {
            return if (it.moveToFirst()) it.getInt(0) else 0
        }
    }

    override fun has(id: ByteArray): Boolean {
        val hex = id.toHex()
        helper.readableDatabase.query(
            "content", arrayOf("media_id"), "id=?", arrayOf(hex), null, null, null
        ).use { c ->
            if (!c.moveToFirst()) return false
            val mediaId = c.getString(0) ?: return false
            return mediaExists(mediaId)
        }
    }

    override fun pathOf(id: ByteArray): String? {
        helper.readableDatabase.query(
            "content", arrayOf("path"), "id=?", arrayOf(id.toHex()), null, null, null
        ).use { c ->
            return if (c.moveToFirst()) c.getString(0) else null
        }
    }

    override fun bits(ids: List<ByteArray>): BooleanArray {
        val result = BooleanArray(ids.size)
        if (ids.isEmpty()) return result

        val hexes = ids.map { it.toHex() }
        val found = HashMap<String, String?>()
        var i = 0
        while (i < hexes.size) {
            val end = minOf(i + 200, hexes.size)
            val chunk = hexes.subList(i, end)
            val placeholders = chunk.joinToString(",") { "?" }
            helper.readableDatabase.query(
                "content", arrayOf("id", "media_id"),
                "id IN ($placeholders)", chunk.toTypedArray(), null, null, null
            ).use { c ->
                while (c.moveToNext()) {
                    found[c.getString(0)] = c.getString(1)
                }
            }
            i = end
        }
        for (idx in hexes.indices) {
            val mediaId = found[hexes[idx]] ?: continue
            result[idx] = mediaId != null && mediaExists(mediaId)
        }
        return result
    }

    override fun put(id: ByteArray, size: Long, path: String, captured: Long, origin: String) {
        val values = ContentValues().apply {
            put("id", id.toHex())
            put("size", size)
            put("media_id", path)
            put("path", path)
            put("captured", captured)
            put("origin", origin)
            put("added_at", System.currentTimeMillis())
        }
        helper.writableDatabase.insertWithOnConflict(
            "content", null, values, SQLiteDatabase.CONFLICT_REPLACE
        )
    }

    override fun count(): Int = rawCount()

    fun hasMediaId(mediaId: String): Boolean {
        helper.readableDatabase.query(
            "content", arrayOf("id"), "media_id=?", arrayOf(mediaId), null, null, null
        ).use { return it.moveToFirst() }
    }

    // ---- IdCache ----

    override fun get(key: String, size: Long, mtime: Long): ByteArray? {
        helper.readableDatabase.query(
            "outgoing", arrayOf("id"), "key=? AND size=? AND mtime=?",
            arrayOf(key, size.toString(), mtime.toString()), null, null, null
        ).use { c ->
            if (!c.moveToFirst()) return null
            val hex = c.getString(0) ?: return null
            return com.gallerycat.core.hexToBytes(hex)
        }
    }

    override fun put(key: String, size: Long, mtime: Long, id: ByteArray) {
        val values = ContentValues().apply {
            put("key", key)
            put("size", size)
            put("mtime", mtime)
            put("id", id.toHex())
            put("updated_at", System.currentTimeMillis())
        }
        helper.writableDatabase.insertWithOnConflict(
            "outgoing", null, values, SQLiteDatabase.CONFLICT_REPLACE
        )
    }

    private fun mediaExists(mediaId: String): Boolean {
        return try {
            val uri = Uri.parse(mediaId)
            when (uri.scheme) {
                "content" -> {
                    resolver.query(uri, arrayOf(MediaStore.MediaColumns._ID), null, null, null)
                        ?.use { it.moveToFirst() } ?: false
                }
                "file" -> File(uri.path ?: return false).exists()
                else -> File(mediaId).exists()
            }
        } catch (e: Exception) {
            false
        }
    }
}

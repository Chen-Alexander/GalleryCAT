package com.gallerycat.data

import android.content.Context
import android.net.Uri
import android.provider.MediaStore
import com.gallerycat.core.ItemReader
import com.gallerycat.core.MediaItem
import com.gallerycat.core.MediaSource
import java.io.FileInputStream
import java.io.IOException

/**
 * 以 MediaStore 作为发送源。
 * 排除 Pictures/GalleryCAT/ 目录：那是本机作为仓库端收下来的内容，
 * 再推回去没有意义（对端本来就有），只会白跑一次 QUERY。
 */
class MediaStoreSource(
    private val context: Context,
    private val includeVault: Boolean = false,
    private val testOnly: Boolean = false
) : MediaSource {

    private val resolver = context.contentResolver

    override fun list(): List<MediaItem> {
        val out = ArrayList<MediaItem>()
        val projection = arrayOf(
            MediaStore.MediaColumns._ID,
            MediaStore.MediaColumns.DISPLAY_NAME,
            MediaStore.MediaColumns.SIZE,
            MediaStore.MediaColumns.DATE_MODIFIED,
            MediaStore.MediaColumns.MIME_TYPE,
            MediaStore.MediaColumns.RELATIVE_PATH,
            "datetaken"
        )
        val collections = listOf(
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
            MediaStore.Video.Media.EXTERNAL_CONTENT_URI
        )
        for (collection in collections) {
            try {
                resolver.query(collection, projection, null, null, null)?.use { c ->
                    val idIdx = c.getColumnIndexOrThrow(MediaStore.MediaColumns._ID)
                    val nameIdx = c.getColumnIndexOrThrow(MediaStore.MediaColumns.DISPLAY_NAME)
                    val sizeIdx = c.getColumnIndexOrThrow(MediaStore.MediaColumns.SIZE)
                    val modIdx = c.getColumnIndexOrThrow(MediaStore.MediaColumns.DATE_MODIFIED)
                    val mimeIdx = c.getColumnIndexOrThrow(MediaStore.MediaColumns.MIME_TYPE)
                    val relIdx = c.getColumnIndexOrThrow(MediaStore.MediaColumns.RELATIVE_PATH)
                    val takenIdx = c.getColumnIndex("datetaken")
                    while (c.moveToNext()) {
                        val rel = c.getString(relIdx) ?: ""
                        if (!includeVault && rel.startsWith("Pictures/GalleryCAT/")) continue
                        // 仅测试模式：只发注入的测试图，避免动用户真实相册
                        if (testOnly && !rel.startsWith("Pictures/GalleryCATTest")) continue
                        val size = c.getLong(sizeIdx)
                        if (size <= 0) continue
                        val id = c.getLong(idIdx)
                        val uri = Uri.withAppendedPath(collection, id.toString())
                        val modifiedSec = c.getLong(modIdx)
                        val taken = if (takenIdx >= 0) c.getLong(takenIdx) else 0L
                        out.add(
                            MediaItem(
                                key = uri.toString(),
                                size = size,
                                name = c.getString(nameIdx) ?: "image_$id",
                                mime = c.getString(mimeIdx) ?: "application/octet-stream",
                                captured = if (taken > 0) taken else modifiedSec * 1000L,
                                mtime = modifiedSec
                            )
                        )
                    }
                }
            } catch (e: Exception) {
                // 单个集合查询失败不应中断整个同步
            }
        }
        return out
    }

    override fun open(item: MediaItem): ItemReader {
        val uri = Uri.parse(item.key)
        val pfd = resolver.openFileDescriptor(uri, "r") ?: throw IOException("无法打开 ${item.name}")
        val fis = FileInputStream(pfd.fileDescriptor)
        return object : ItemReader {
            private val channel = fis.channel

            override fun seek(offset: Long) {
                channel.position(offset)
            }

            override fun read(buf: ByteArray, off: Int, len: Int): Int = fis.read(buf, off, len)

            override fun close() {
                runCatching { fis.close() }
                runCatching { pfd.close() }
            }
        }
    }
}

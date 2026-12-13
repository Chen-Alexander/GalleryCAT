package com.gallerycat.debug

import android.content.ContentValues
import android.content.Context
import android.graphics.Bitmap
import android.net.Uri
import android.provider.MediaStore
import java.io.ByteArrayOutputStream
import java.util.Random

/**
 * 仅用于自动化测试：向 MediaStore 注入内容可控的测试图片。
 * 随机像素保证每张图的指纹唯一；[duplicateFirst] 用来造"字节完全相同但文件名不同"的副本，
 * 专门验证接收端不会写第二份。
 */
object TestMedia {

    const val TEST_DIR = "Pictures/GalleryCATTest"

    fun inject(context: Context, count: Int, width: Int, height: Int): List<Uri> {
        val resolver = context.contentResolver
        val created = ArrayList<Uri>()
        repeat(count) { index ->
            val seed = System.nanoTime() + index * 104729L
            val bytes = renderNoise(seed, width, height)
            val values = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, "gcat_${seed}_${index}.jpg")
                put(MediaStore.MediaColumns.MIME_TYPE, "image/jpeg")
                put(MediaStore.MediaColumns.RELATIVE_PATH, TEST_DIR)
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            val uri = resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values) ?: return@repeat
            resolver.openOutputStream(uri)?.use { it.write(bytes) }
            values.clear()
            values.put(MediaStore.MediaColumns.IS_PENDING, 0)
            resolver.update(uri, values, null, null)
            created.add(uri)
        }
        return created
    }

    /** 把测试目录里第一张图原样再插一份（字节完全相同，名字不同）。 */
    fun duplicateFirst(context: Context): Uri? {
        val resolver = context.contentResolver
        val projection = arrayOf(MediaStore.MediaColumns._ID, MediaStore.MediaColumns.DISPLAY_NAME)
        val selection = "${MediaStore.MediaColumns.RELATIVE_PATH} LIKE ?"
        val args = arrayOf("$TEST_DIR%")
        var source: Uri? = null
        resolver.query(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, projection, selection, args, "_id ASC")?.use { c ->
            if (c.moveToFirst()) {
                source = Uri.withAppendedPath(
                    MediaStore.Images.Media.EXTERNAL_CONTENT_URI, c.getLong(0).toString()
                )
            }
        }
        val src = source ?: return null
        val bytes = resolver.openInputStream(src)?.use { it.readBytes() } ?: return null

        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, "gcat_dup_${System.currentTimeMillis()}.jpg")
            put(MediaStore.MediaColumns.MIME_TYPE, "image/jpeg")
            put(MediaStore.MediaColumns.RELATIVE_PATH, TEST_DIR)
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val uri = resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values) ?: return null
        resolver.openOutputStream(uri)?.use { it.write(bytes) }
        values.clear()
        values.put(MediaStore.MediaColumns.IS_PENDING, 0)
        resolver.update(uri, values, null, null)
        return uri
    }

    /**
     * 用 debug assets 里的固定 JPEG 注入，保证两台设备上**字节完全一致**（用于跨设备去重验证）。
     * [padBytes] 在 EOI 之后追加 0 字节：文件仍是合法 JPEG，但长度可控，便于造大文件测续传。
     */
    fun injectAsset(context: Context, assetName: String, padBytes: Int, label: String?): Uri? {
        val base = context.assets.open("testimg/$assetName.jpg").use { it.readBytes() }
        val resolver = context.contentResolver
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, label ?: "gcat_${assetName}_${System.currentTimeMillis()}.jpg")
            put(MediaStore.MediaColumns.MIME_TYPE, "image/jpeg")
            put(MediaStore.MediaColumns.RELATIVE_PATH, TEST_DIR)
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val uri = resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values) ?: return null
        resolver.openOutputStream(uri)?.use { out ->
            out.write(base)
            // 分块写入填充，避免一次分配几百 MB 把进程 OOM 掉
            var remaining = padBytes
            val chunk = ByteArray(1024 * 1024)
            while (remaining > 0) {
                val n = minOf(chunk.size, remaining)
                out.write(chunk, 0, n)
                remaining -= n
            }
        }
        values.clear()
        values.put(MediaStore.MediaColumns.IS_PENDING, 0)
        resolver.update(uri, values, null, null)
        return uri
    }

    fun count(context: Context): Int {
        val resolver = context.contentResolver
        resolver.query(
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
            arrayOf(MediaStore.MediaColumns._ID),
            "${MediaStore.MediaColumns.RELATIVE_PATH} LIKE ?",
            arrayOf("$TEST_DIR%"),
            null
        )?.use { return it.count }
        return 0
    }

    fun clear(context: Context) {
        context.contentResolver.delete(
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
            "${MediaStore.MediaColumns.RELATIVE_PATH} LIKE ?",
            arrayOf("$TEST_DIR%")
        )
    }

    private fun renderNoise(seed: Long, width: Int, height: Int): ByteArray {
        val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
        val random = Random(seed)
        val pixels = IntArray(width * height)
        for (i in pixels.indices) pixels[i] = random.nextInt()
        bitmap.setPixels(pixels, 0, width, 0, 0, width, height)
        val out = ByteArrayOutputStream()
        bitmap.compress(Bitmap.CompressFormat.JPEG, 95, out)
        bitmap.recycle()
        return out.toByteArray()
    }
}

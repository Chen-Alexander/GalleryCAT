package com.gallerycat.data

import android.content.Context
import com.gallerycat.core.ContentHasher
import com.gallerycat.core.toHex
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * 基线索引：把本机全部图片/视频算一遍内容指纹写进 content 表。
 * 这是"哪些照片传过、哪些没传过"唯一可靠的答案来源。
 * 可中断、可续跑：已按 media_id 入过索引的条目直接跳过。
 */
class BaselineScanner(
    private val context: Context,
    private val index: AndroidIndex
) {
    data class Progress(
        val done: Int,
        val total: Int,
        val current: String,
        val newIndexed: Int,
        val alreadyIndexed: Int
    )

    @Volatile
    private var cancelled = false

    fun cancel() {
        cancelled = true
    }

    /** 返回本次新入库的数量。 */
    fun run(onProgress: (Progress) -> Unit): Int {
        val source = MediaStoreSource(context, includeVault = true)
        val items = source.list()
        val total = items.size
        val done = AtomicInteger(0)
        val added = AtomicInteger(0)
        val skipped = AtomicInteger(0)
        if (total == 0) {
            onProgress(Progress(0, 0, "", 0, 0))
            return 0
        }

        val pool = Executors.newFixedThreadPool(3)
        try {
            for (item in items) {
                if (cancelled) break
                pool.submit {
                    if (cancelled) return@submit
                    try {
                        if (index.hasMediaId(item.key)) {
                            skipped.incrementAndGet()
                        } else {
                            val hasher = ContentHasher()
                            context.contentResolver.openInputStream(android.net.Uri.parse(item.key))?.use { input ->
                                val buf = ByteArray(256 * 1024)
                                while (true) {
                                    val n = input.read(buf)
                                    if (n <= 0) break
                                    hasher.update(buf, 0, n)
                                }
                            }
                            index.put(hasher.finish(), item.size, item.key, item.captured, "local")
                            added.incrementAndGet()
                        }
                    } catch (e: Exception) {
                        // 单个文件读失败（损坏/权限）不应中断整体
                    }
                    val d = done.incrementAndGet()
                    if (d % 8 == 0 || d == total) {
                        onProgress(Progress(d, total, item.name, added.get(), skipped.get()))
                    }
                }
            }
        } finally {
            pool.shutdown()
            runCatching { pool.awaitTermination(30, TimeUnit.MINUTES) }
        }
        onProgress(Progress(done.get(), total, "", added.get(), skipped.get()))
        return added.get()
    }
}

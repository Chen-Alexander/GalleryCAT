package com.gallerycat.core

import java.io.Closeable

/** 本机身份。id 为 16 字节随机，持久化。 */
data class PeerIdentity(val id: ByteArray, val name: String)

/** 接收端"我持有什么"的权威索引。实现方需保证内容指纹唯一。 */
interface ContentIndex {
    /** 不仅要索引里有，对应文件还必须真实存在（防止索引指向已删除文件）。 */
    fun has(id: ByteArray): Boolean
    fun pathOf(id: ByteArray): String?
    fun bits(ids: List<ByteArray>): BooleanArray
    fun put(id: ByteArray, size: Long, path: String, captured: Long, origin: String)
    fun count(): Int
}

data class IncomingMeta(
    val name: String,
    val mime: String,
    val captured: Long,
    val device: String
)

/** 接收端分块落盘。偏移一律以实际已写字节为准，保证崩溃后可续传。 */
interface PartStore {
    /** 返回续传起点（已写字节数）。首次为 0。 */
    fun begin(id: ByteArray, size: Long, meta: IncomingMeta): Long
    fun write(id: ByteArray, offset: Long, data: ByteArray, off: Int, len: Int)
    /** 校验并原子落库，返回最终路径。指纹不符必须抛 [HashMismatchException]。 */
    fun finish(id: ByteArray): String
    fun abort(id: ByteArray)
    fun freeBytes(): Long
}

class HashMismatchException(message: String) : RuntimeException(message)

class SpaceException(message: String) : RuntimeException(message)

/** 发送端的一个媒体条目。 */
data class MediaItem(
    val key: String,
    val size: Long,
    val name: String,
    val mime: String,
    val captured: Long,
    val mtime: Long
)

/** 可随机定位的读取器。 */
interface ItemReader : Closeable {
    fun seek(offset: Long)
    fun read(buf: ByteArray, off: Int, len: Int): Int
}

interface MediaSource {
    fun list(): List<MediaItem>
    fun open(item: MediaItem): ItemReader
}

/** 发送端的指纹缓存，按 (key,size,mtime) 失效。 */
interface IdCache {
    fun get(key: String, size: Long, mtime: Long): ByteArray?
    fun put(key: String, size: Long, mtime: Long, id: ByteArray)
}

data class SendProgress(
    val state: String,
    val doneFiles: Int,
    val totalFiles: Int,
    val doneBytes: Long,
    val totalBytes: Long,
    val currentName: String,
    val speedBps: Long,
    val skipped: Int
)

interface ProgressListener {
    fun onProgress(p: SendProgress)
    fun onLog(line: String)
}

/** 接收端（仓库端）的实时进度，供安卓 UI 展示；每次回调都是一份完整快照。 */
data class ReceiveProgress(
    val active: Boolean,
    val peerName: String,
    /** 本次会话已完整入库的文件数（不含因重复而跳过的）。 */
    val doneFiles: Int,
    val doneBytes: Long,
    val currentName: String,
    /** 当前文件已接收到的字节偏移。 */
    val currentOffset: Long,
    val currentSize: Long,
    /** 对端已有 / 重复内容而跳过的文件数。 */
    val skipped: Int,
    val speedBps: Long
)

/** 通用日志接口，Android 与 JVM 测试各给一个实现。 */
fun interface Logger {
    fun log(line: String)
}

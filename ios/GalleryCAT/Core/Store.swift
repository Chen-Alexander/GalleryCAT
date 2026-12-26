// Store.swift
// 职责：SQLite 索引库（content / outgoing / transfer_journal / settings），
//        是"本机拥有哪些内容"和"哪些还没发出去"的唯一持久化事实源。
//        内容身份为 16 字节 ContentId，落库统一存 32 字符 hex TEXT。

import Foundation
import SQLite3

// MARK: - 记录结构

struct ContentRecord {
    let id: ContentId
    let size: Int64
    let mediaId: String?
    let path: String?
    let captured: Int64
}

enum OutgoingState: String {
    case pending
    case hashed
    case present
    case needUpload = "need_upload"
    case uploading
    case done
    case failed

    static func parse(_ raw: String) -> OutgoingState {
        return OutgoingState(rawValue: raw) ?? .pending
    }
}

struct OutgoingRecord {
    let assetId: String
    let size: Int64
    let mtime: Int64
    let contentId: ContentId?
    let state: OutgoingState
    let failCount: Int
    let stagedPath: String?
}

struct AssetSeed {
    let assetId: String
    let size: Int64
    let mtime: Int64
}

struct JournalRecord {
    let contentId: ContentId
    let device: String
    let name: String
    let size: Int64
    let received: Int64
    let startedAt: Int64
    let updatedAt: Int64
}

/// 配对资源（Live Photo 的照片 / 配对视频）的暂存记录。
/// 两条都到齐后合成一个 Live Photo；只到一条且超过 10 分钟，就把已到的那条按普通文件入库。
struct LivePairRecord {
    let groupId: String
    let stillPath: String?
    let videoPath: String?
    let createdAt: Int64
}

struct OutgoingStats {
    let totalFiles: Int
    let doneFiles: Int
    let totalBytes: Int64
    let doneBytes: Int64
    let pendingFiles: Int
    let indexedFiles: Int
}

enum StoreError: Error, CustomStringConvertible {
    case openFailed(String)
    case closed
    case sqlite(String)

    var description: String {
        switch self {
        case .openFailed(let message):
            return "打开索引库失败：\(message)"
        case .closed:
            return "索引库已关闭"
        case .sqlite(let message):
            return "索引库错误：\(message)"
        }
    }
}

// MARK: - SQLite 薄封装

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private final class SQLiteDatabase {
    private var handle: OpaquePointer?

    init(path: String) throws {
        var opened: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let result = sqlite3_open_v2(path, &opened, flags, nil)
        guard result == SQLITE_OK, let database = opened else {
            var message = "code \(result)"
            if let database = opened {
                message = String(cString: sqlite3_errmsg(database))
                sqlite3_close(database)
            }
            throw StoreError.openFailed("\(path)：\(message)")
        }
        handle = database
        sqlite3_busy_timeout(database, 5000)
        try execute("PRAGMA journal_mode=WAL;")
        try execute("PRAGMA synchronous=NORMAL;")
    }

    deinit {
        if let handle = handle {
            sqlite3_close(handle)
        }
    }

    func execute(_ sql: String) throws {
        guard let handle = handle else { throw StoreError.closed }
        var errorPointer: UnsafeMutablePointer<Int8>?
        let result = sqlite3_exec(handle, sql, nil, nil, &errorPointer)
        guard result == SQLITE_OK else {
            var message = "code \(result)"
            if let pointer = errorPointer {
                message = String(cString: pointer)
                sqlite3_free(pointer)
            }
            throw StoreError.sqlite(message)
        }
    }

    func prepare(_ sql: String) throws -> SQLiteStatement {
        guard let handle = handle else { throw StoreError.closed }
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard result == SQLITE_OK, let prepared = statement else {
            throw StoreError.sqlite(String(cString: sqlite3_errmsg(handle)))
        }
        return SQLiteStatement(handle: prepared, database: handle)
    }

    var changes: Int {
        guard let handle = handle else { return 0 }
        return Int(sqlite3_changes(handle))
    }
}

private final class SQLiteStatement {
    private let handle: OpaquePointer
    private let database: OpaquePointer

    init(handle: OpaquePointer, database: OpaquePointer) {
        self.handle = handle
        self.database = database
    }

    deinit {
        sqlite3_finalize(handle)
    }

    func reset() {
        sqlite3_reset(handle)
    }

    func clearBindings() {
        sqlite3_clear_bindings(handle)
    }

    func bindText(_ index: Int32, _ value: String) {
        sqlite3_bind_text(handle, index, value, -1, sqliteTransient)
    }

    func bindInt64(_ index: Int32, _ value: Int64) {
        sqlite3_bind_int64(handle, index, value)
    }

    func bindNull(_ index: Int32) {
        sqlite3_bind_null(handle, index)
    }

    @discardableResult
    func step() throws -> Bool {
        let result = sqlite3_step(handle)
        switch result {
        case SQLITE_ROW:
            return true
        case SQLITE_DONE:
            return false
        default:
            throw StoreError.sqlite(String(cString: sqlite3_errmsg(database)))
        }
    }

    func columnInt64(_ index: Int32) -> Int64 {
        return sqlite3_column_int64(handle, index)
    }

    func columnText(_ index: Int32) -> String? {
        guard sqlite3_column_type(handle, index) != SQLITE_NULL else { return nil }
        guard let pointer = sqlite3_column_text(handle, index) else { return nil }
        return String(cString: pointer)
    }
}

// MARK: - Store

final class Store {
    private let queue = DispatchQueue(label: "com.gallerycat.store")
    private var database: SQLiteDatabase?

    init(path: String) throws {
        let fileManager = FileManager.default
        let directory = (path as NSString).deletingLastPathComponent
        if !directory.isEmpty && !fileManager.fileExists(atPath: directory) {
            try fileManager.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: nil)
        }
        let database = try SQLiteDatabase(path: path)
        self.database = database
        try createSchema(database)
        rebaseStoredAbsolutePaths(database)
        repairOrphanedContentLinks(database)
    }

    func close() {
        queue.sync {
            self.database = nil
        }
    }

    private func withDatabase<T>(_ body: (SQLiteDatabase) throws -> T) throws -> T {
        return try queue.sync {
            guard let database = self.database else { throw StoreError.closed }
            return try body(database)
        }
    }

    private func createSchema(_ database: SQLiteDatabase) throws {
        try database.execute("""
        CREATE TABLE IF NOT EXISTS content (
            id TEXT PRIMARY KEY,
            size INTEGER NOT NULL,
            media_id TEXT,
            path TEXT,
            captured INTEGER,
            origin TEXT,
            added_at INTEGER
        );
        CREATE TABLE IF NOT EXISTS outgoing (
            asset_id TEXT PRIMARY KEY,
            size INTEGER NOT NULL,
            mtime INTEGER NOT NULL,
            content_id TEXT,
            state TEXT NOT NULL,
            fail_count INTEGER NOT NULL DEFAULT 0,
            staged_path TEXT,
            updated_at INTEGER NOT NULL,
            needs_cloud INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX IF NOT EXISTS idx_outgoing_state ON outgoing(state);
        CREATE TABLE IF NOT EXISTS transfer_journal (
            content_id TEXT PRIMARY KEY,
            device TEXT,
            name TEXT,
            size INTEGER,
            received INTEGER,
            started_at INTEGER,
            updated_at INTEGER
        );
        CREATE TABLE IF NOT EXISTS settings (
            key TEXT PRIMARY KEY,
            value TEXT
        );
        CREATE TABLE IF NOT EXISTS live_pairs (
            group_id    TEXT PRIMARY KEY,
            still_path  TEXT,
            video_path  TEXT,
            created_at  INTEGER
        );
        """)
        // 旧库迁移：给 outgoing 补 needs_cloud 列（列已存在时 SQLite 会报错，忽略即可）。
        try? database.execute("ALTER TABLE outgoing ADD COLUMN needs_cloud INTEGER NOT NULL DEFAULT 0")
    }

    /// 覆盖安装（Sideloadly 重签）后 App 数据容器的 UUID 可能变化，数据库里存过的绝对路径
    /// （staged_path / content.path / live_pairs 两列）会指向旧容器而无法访问（NSCocoaError 513）。
    /// 启动时把这些路径的容器前缀替换成当前 NSHomeDirectory()，文件本身已随容器迁移。
    private func rebaseStoredAbsolutePaths(_ database: SQLiteDatabase) {
        let home = NSHomeDirectory()
        let columns: [(String, String)] = [
            ("outgoing", "staged_path"),
            ("content", "path"),
            ("live_pairs", "still_path"),
            ("live_pairs", "video_path")
        ]
        for (table, column) in columns {
            var rows: [(Int64, String)] = []
            do {
                let statement = try database.prepare("SELECT rowid, \(column) FROM \(table) WHERE \(column) IS NOT NULL AND \(column) != ''")
                while try statement.step() {
                    if let value = statement.columnText(1) {
                        rows.append((statement.columnInt64(0), value))
                    }
                }
            } catch {
                continue
            }
            if rows.isEmpty { continue }
            let update: SQLiteStatement?
            do {
                update = try database.prepare("UPDATE \(table) SET \(column) = ? WHERE rowid = ?")
            } catch {
                continue
            }
            for (rowid, oldPath) in rows {
                // 找到路径中属于 App 容器的固定段（Library/ 或 Documents/），保留其后缀。
                let libraryRange = oldPath.range(of: "/Library/", options: .backwards)
                let documentsRange = oldPath.range(of: "/Documents/", options: .backwards)
                let range = libraryRange ?? documentsRange
                guard let marker = range else { continue }
                let root = String(oldPath[..<marker.lowerBound])
                if root == home { continue }
                let newPath = home + String(oldPath[marker.lowerBound...])
                update?.reset()
                update?.clearBindings()
                update?.bindText(1, newPath)
                update?.bindInt64(2, rowid)
                _ = try? update?.step()
            }
        }
    }

    // MARK: content

    func contentRecord(id: ContentId) throws -> ContentRecord? {
        return try withDatabase { database in
            let statement = try database.prepare("""
            SELECT id, size, media_id, path, captured FROM content WHERE id = ? LIMIT 1
            """)
            statement.bindText(1, id.hex)
            guard try statement.step() else { return nil }
            return Store.contentRecord(from: statement)
        }
    }

    func contentRecords(ids: [ContentId]) throws -> [ContentId: ContentRecord] {
        if ids.isEmpty { return [:] }
        return try withDatabase { database in
            let statement = try database.prepare("""
            SELECT id, size, media_id, path, captured FROM content WHERE id = ? LIMIT 1
            """)
            var result: [ContentId: ContentRecord] = [:]
            for id in ids {
                statement.reset()
                statement.clearBindings()
                statement.bindText(1, id.hex)
                if try statement.step(), let record = Store.contentRecord(from: statement) {
                    result[id] = record
                }
            }
            return result
        }
    }

    /// 返回 false 表示该内容已经存在（幂等路径）。
    @discardableResult
    func insertContent(id: ContentId, size: Int64, mediaId: String?, path: String?, captured: Int64, origin: String) throws -> Bool {
        return try withDatabase { database in
            let statement = try database.prepare("""
            INSERT OR IGNORE INTO content(id, size, media_id, path, captured, origin, added_at)
            VALUES(?, ?, ?, ?, ?, ?, ?)
            """)
            statement.bindText(1, id.hex)
            statement.bindInt64(2, size)
            if let mediaId = mediaId {
                statement.bindText(3, mediaId)
            } else {
                statement.bindNull(3)
            }
            if let path = path {
                statement.bindText(4, path)
            } else {
                statement.bindNull(4)
            }
            statement.bindInt64(5, captured)
            statement.bindText(6, origin)
            statement.bindInt64(7, Proto.nowMs())
            try statement.step()
            return database.changes > 0
        }
    }

    func updateContentMediaId(id: ContentId, mediaId: String, path: String?) throws {
        try withDatabase { database in
            let statement = try database.prepare("UPDATE content SET media_id = ?, path = ? WHERE id = ?")
            statement.bindText(1, mediaId)
            if let path = path {
                statement.bindText(2, path)
            } else {
                statement.bindNull(2)
            }
            statement.bindText(3, id.hex)
            try statement.step()
        }
    }

    func deleteContent(id: ContentId) throws {
        try withDatabase { database in
            let statement = try database.prepare("DELETE FROM content WHERE id = ?")
            statement.bindText(1, id.hex)
            try statement.step()
        }
    }

    func contentCount() throws -> Int {
        return try withDatabase { database in
            let statement = try database.prepare("SELECT COUNT(*) FROM content")
            guard try statement.step() else { return 0 }
            return Int(statement.columnInt64(0))
        }
    }

    // MARK: outgoing

    /// PhotoKit 偶尔会把整库资产的 modificationDate 刷新成同一时刻（本机 2026-12-26 遇到：
    /// 18821 条 mtime 全变、size 全没变），upsertAssets 把它误判为内容变化，清空了
    /// content_id 并把状态重置成 pending，界面看起来就像“索引没了、重新开始索引”。
    /// 当丢失 content_id 的 pending 条目超过一半、且 content 表里仍能按
    /// (localIdentifier, size) 唯一匹配回来时，自动重新关联为 hashed（随后 QUERY 会判定安卓已有）。
    private func repairOrphanedContentLinks(_ database: SQLiteDatabase) {
        var total = 0
        var orphans = 0
        do {
            let st = try database.prepare("SELECT COUNT(*) FROM outgoing")
            if try st.step() { total = Int(st.columnInt64(0)) }
            let st2 = try database.prepare("SELECT COUNT(*) FROM outgoing WHERE content_id IS NULL AND state = 'pending'")
            if try st2.step() { orphans = Int(st2.columnInt64(0)) }
        } catch {
            return
        }
        guard total > 200, orphans > total / 2 else { return }
        do {
            // 先把 content 表读进内存，建 (media_id,size) → id 的唯一映射。
            // 不要在 SQL 里做逐行相关子查询：在 18815 行的表上实测会超过 20 秒，
            // 触发 iOS 启动看门狗 0x8BADF00D（v18 的教训）。内存字典 + 单事务批量更新是毫秒级。
            var lookup: [String: String] = [:]
            let contentStmt = try database.prepare("SELECT id, size, media_id FROM content WHERE media_id IS NOT NULL AND media_id != ''")
            while try contentStmt.step() {
                guard let id = contentStmt.columnText(0), let mid = contentStmt.columnText(2) else { continue }
                let key = mid + "\u{1}" + String(contentStmt.columnInt64(1))
                if lookup[key] != nil {
                    lookup[key] = ""   // 有歧义（同 media_id+size 多条）就不自动关联
                } else {
                    lookup[key] = id
                }
            }
            let select = try database.prepare("SELECT asset_id, size FROM outgoing WHERE content_id IS NULL AND state = 'pending'")
            var pairs: [(String, String)] = []
            while try select.step() {
                guard let aid = select.columnText(0) else { continue }
                let base = aid.hasSuffix("#pairedVideo") ? String(aid.dropLast(12)) : aid
                let key = base + "\u{1}" + String(select.columnInt64(1))
                if let cid = lookup[key], !cid.isEmpty { pairs.append((aid, cid)) }
            }
            guard !pairs.isEmpty else { return }
            try database.execute("BEGIN IMMEDIATE;")
            do {
                let update = try database.prepare("UPDATE outgoing SET content_id = ?, state = 'hashed', fail_count = 0, needs_cloud = 0, updated_at = ? WHERE asset_id = ? AND content_id IS NULL AND state = 'pending'")
                let now = Proto.nowMs()
                for (aid, cid) in pairs {
                    update.reset()
                    update.clearBindings()
                    update.bindText(1, cid)
                    update.bindInt64(2, now)
                    update.bindText(3, aid)
                    try update.step()
                }
                try database.execute("COMMIT;")
            } catch {
                try? database.execute("ROLLBACK;")
                throw error
            }
        } catch {
            // 自愈失败不阻塞启动；下次启动再尝试
        }
    }

    func upsertAssets(_ assets: [AssetSeed]) throws {
        if assets.isEmpty { return }
        try withDatabase { database in
            // 先看这轮扫描有多少条既有资产的 mtime 变了。若大面积（>1/3）同时变化，
            // 多半是 PhotoKit 整库刷新 modificationDate 而非用户逐张编辑：这轮忽略 mtime 变化，
            // 保留已有的 content_id / 状态，避免把整个索引重置。少数几张真被编辑时仍按原逻辑重置。
            var previousMtimes: [String: Int64] = [:]
            if let m = try? database.prepare("SELECT asset_id, mtime FROM outgoing") {
                while try m.step() {
                    if let id = m.columnText(0) { previousMtimes[id] = m.columnInt64(1) }
                }
            }
            var changedCount = 0
            for asset in assets {
                if let old = previousMtimes[asset.assetId], old != asset.mtime { changedCount += 1 }
            }
            let ignoreMtimeChurn = previousMtimes.count > 100 && changedCount > max(50, previousMtimes.count / 3)
            try database.execute("BEGIN IMMEDIATE;")
            do {
                let statement = try database.prepare("""
                INSERT INTO outgoing(asset_id, size, mtime, content_id, state, fail_count, staged_path, updated_at)
                VALUES(?, ?, ?, NULL, 'pending', 0, NULL, ?)
                ON CONFLICT(asset_id) DO UPDATE SET
                    content_id = CASE WHEN (?5 = 1) OR (outgoing.mtime = excluded.mtime
                                       AND (excluded.size = 0 OR outgoing.size = excluded.size))
                                      THEN outgoing.content_id ELSE NULL END,
                    state = CASE WHEN (?5 = 1) OR (outgoing.mtime = excluded.mtime
                                  AND (excluded.size = 0 OR outgoing.size = excluded.size))
                                 THEN outgoing.state ELSE 'pending' END,
                    fail_count = CASE WHEN (?5 = 1) OR (outgoing.mtime = excluded.mtime
                                       AND (excluded.size = 0 OR outgoing.size = excluded.size))
                                      THEN outgoing.fail_count ELSE 0 END,
                    staged_path = CASE WHEN (?5 = 1) OR (outgoing.mtime = excluded.mtime
                                        AND (excluded.size = 0 OR outgoing.size = excluded.size))
                                       THEN outgoing.staged_path ELSE NULL END,
                    size = CASE WHEN excluded.size = 0 AND outgoing.size > 0
                                THEN outgoing.size ELSE excluded.size END,
                    mtime = excluded.mtime,
                    updated_at = excluded.updated_at
                """)
                let now = Proto.nowMs()
                for asset in assets {
                    statement.reset()
                    statement.clearBindings()
                    statement.bindText(1, asset.assetId)
                    statement.bindInt64(2, asset.size)
                    statement.bindInt64(3, asset.mtime)
                    statement.bindInt64(4, now)
                    statement.bindInt64(5, ignoreMtimeChurn ? 1 : 0)
                    try statement.step()
                }
                try database.execute("COMMIT;")
            } catch {
                try? database.execute("ROLLBACK;")
                throw error
            }
        }
    }

    /// 待索引且**尚未确认是否仅云端**的条目（needs_cloud = 0）：走纯本地读取，不下载。
    func localPendingRecords(limit: Int) throws -> [OutgoingRecord] {
        return try withDatabase { database in
            let statement = try database.prepare("""
            SELECT asset_id, size, mtime, content_id, state, fail_count, staged_path
            FROM outgoing
            WHERE content_id IS NULL AND state = 'pending' AND needs_cloud = 0
            ORDER BY mtime ASC, asset_id ASC
            LIMIT ?
            """)
            statement.bindInt64(1, Int64(limit))
            var records: [OutgoingRecord] = []
            while try statement.step() {
                if let record = Store.outgoingRecord(from: statement) {
                    records.append(record)
                }
            }
            return records
        }
    }

    /// 已确认仅存在于 iCloud 的条目：本地全部处理完之后再下载并计算指纹。
    func cloudPendingRecords(limit: Int) throws -> [OutgoingRecord] {
        return try withDatabase { database in
            let statement = try database.prepare("""
            SELECT asset_id, size, mtime, content_id, state, fail_count, staged_path
            FROM outgoing
            WHERE content_id IS NULL AND state = 'pending' AND needs_cloud = 1
            ORDER BY mtime ASC, asset_id ASC
            LIMIT ?
            """)
            statement.bindInt64(1, Int64(limit))
            var records: [OutgoingRecord] = []
            while try statement.step() {
                if let record = Store.outgoingRecord(from: statement) {
                    records.append(record)
                }
            }
            return records
        }
    }

    func markNeedsCloud(assetId: String) throws {
        try withDatabase { database in
            let statement = try database.prepare("""
            UPDATE outgoing SET needs_cloud = 1, updated_at = ? WHERE asset_id = ?
            """)
            statement.bindInt64(1, Proto.nowMs())
            statement.bindText(2, assetId)
            try statement.step()
        }
    }

    func setContentId(assetId: String, contentId: ContentId, stagedPath: String?, state: OutgoingState) throws {
        try withDatabase { database in
            let statement = try database.prepare("""
            UPDATE outgoing SET content_id = ?, staged_path = ?, state = ?, updated_at = ? WHERE asset_id = ?
            """)
            statement.bindText(1, contentId.hex)
            if let stagedPath = stagedPath {
                statement.bindText(2, stagedPath)
            } else {
                statement.bindNull(2)
            }
            statement.bindText(3, state.rawValue)
            statement.bindInt64(4, Proto.nowMs())
            statement.bindText(5, assetId)
            try statement.step()
        }
    }

    func setState(assetId: String, state: OutgoingState, failCount: Int? = nil) throws {
        try withDatabase { database in
            let statement: SQLiteStatement
            if let failCount = failCount {
                statement = try database.prepare("""
                UPDATE outgoing SET state = ?, fail_count = ?, updated_at = ? WHERE asset_id = ?
                """)
                statement.bindText(1, state.rawValue)
                statement.bindInt64(2, Int64(failCount))
                statement.bindInt64(3, Proto.nowMs())
                statement.bindText(4, assetId)
            } else {
                statement = try database.prepare("""
                UPDATE outgoing SET state = ?, updated_at = ? WHERE asset_id = ?
                """)
                statement.bindText(1, state.rawValue)
                statement.bindInt64(2, Proto.nowMs())
                statement.bindText(3, assetId)
            }
            try statement.step()
        }
    }

    func setStagedPath(assetId: String, path: String?) throws {
        try withDatabase { database in
            let statement = try database.prepare("UPDATE outgoing SET staged_path = ? WHERE asset_id = ?")
            if let path = path {
                statement.bindText(1, path)
            } else {
                statement.bindNull(1)
            }
            statement.bindText(2, assetId)
            try statement.step()
        }
    }

    /// PHAssetResource.fileSize 对 iCloud 资源可能为 0，算完指纹后用真实长度覆盖。
    func updateOutgoingSize(assetId: String, size: Int64) throws {
        try withDatabase { database in
            let statement = try database.prepare("UPDATE outgoing SET size = ?, updated_at = ? WHERE asset_id = ?")
            statement.bindInt64(1, size)
            statement.bindInt64(2, Proto.nowMs())
            statement.bindText(3, assetId)
            try statement.step()
        }
    }

    /// 新一轮会话开始时调用：
    /// - 已算出指纹的 failed/uploading/need_upload → need_upload
    /// - 还没有指纹的 failed（索引连续失败）→ pending，让索引流水线重试
    func resetFailedAndInterrupted() throws {
        try withDatabase { database in
            let statement = try database.prepare("""
            UPDATE outgoing
            SET state = CASE WHEN content_id IS NULL THEN 'pending' ELSE 'need_upload' END,
                fail_count = 0,
                updated_at = ?
            WHERE state IN ('failed', 'uploading', 'need_upload')
            """)
            statement.bindInt64(1, Proto.nowMs())
            try statement.step()
        }
    }

    /// 索引阶段连续失败、还没有指纹的条目，在流水线重启时允许再试。
    func retryFailedIndexing() throws {
        try withDatabase { database in
            let statement = try database.prepare("""
            UPDATE outgoing SET state = 'pending', fail_count = 0, updated_at = ?
            WHERE state = 'failed' AND content_id IS NULL
            """)
            statement.bindInt64(1, Proto.nowMs())
            try statement.step()
        }
    }

    func queryCandidates(limit: Int) throws -> [OutgoingRecord] {
        return try withDatabase { database in
            let statement = try database.prepare("""
            SELECT asset_id, size, mtime, content_id, state, fail_count, staged_path
            FROM outgoing
            WHERE content_id IS NOT NULL AND state IN ('hashed', 'need_upload')
            ORDER BY needs_cloud ASC, updated_at ASC, asset_id ASC
            LIMIT ?
            """)
            statement.bindInt64(1, Int64(limit))
            var records: [OutgoingRecord] = []
            while try statement.step() {
                if let record = Store.outgoingRecord(from: statement) {
                    records.append(record)
                }
            }
            return records
        }
    }

    /// 取接下来要发送的最多 `limit` 条（与 nextNeedUpload 同序），供后台预取。
    func needUploadRecords(limit: Int) throws -> [OutgoingRecord] {
        return try withDatabase { database in
            let statement = try database.prepare("""
            SELECT asset_id, size, mtime, content_id, state, fail_count, staged_path
            FROM outgoing
            WHERE content_id IS NOT NULL AND state = 'need_upload'
            ORDER BY updated_at ASC, asset_id ASC
            LIMIT ?
            """)
            statement.bindInt64(1, Int64(limit))
            var records: [OutgoingRecord] = []
            while try statement.step() {
                if let record = Store.outgoingRecord(from: statement) {
                    records.append(record)
                }
            }
            return records
        }
    }

    func nextNeedUpload() throws -> OutgoingRecord? {
        return try withDatabase { database in
            let statement = try database.prepare("""
            SELECT asset_id, size, mtime, content_id, state, fail_count, staged_path
            FROM outgoing
            WHERE content_id IS NOT NULL AND state = 'need_upload'
            ORDER BY updated_at ASC, asset_id ASC
            LIMIT 1
            """)
            guard try statement.step() else { return nil }
            return Store.outgoingRecord(from: statement)
        }
    }

    func outgoingRecord(assetId: String) throws -> OutgoingRecord? {
        return try withDatabase { database in
            let statement = try database.prepare("""
            SELECT asset_id, size, mtime, content_id, state, fail_count, staged_path
            FROM outgoing WHERE asset_id = ? LIMIT 1
            """)
            statement.bindText(1, assetId)
            guard try statement.step() else { return nil }
            return Store.outgoingRecord(from: statement)
        }
    }

    func deleteOutgoing(assetId: String) throws {
        try withDatabase { database in
            let statement = try database.prepare("DELETE FROM outgoing WHERE asset_id = ?")
            statement.bindText(1, assetId)
            try statement.step()
        }
    }

    func unindexedCount() throws -> Int {
        return try withDatabase { database in
            let statement = try database.prepare("""
            SELECT COUNT(*) FROM outgoing WHERE content_id IS NULL AND state = 'pending'
            """)
            guard try statement.step() else { return 0 }
            return Int(statement.columnInt64(0))
        }
    }

    func outgoingCount() throws -> Int {
        return try withDatabase { database in
            let statement = try database.prepare("SELECT COUNT(*) FROM outgoing")
            guard try statement.step() else { return 0 }
            return Int(statement.columnInt64(0))
        }
    }

    func bumpFailCount(assetId: String) throws -> Int {
        return try withDatabase { database in
            let update = try database.prepare("""
            UPDATE outgoing SET fail_count = fail_count + 1, updated_at = ? WHERE asset_id = ?
            """)
            update.bindInt64(1, Proto.nowMs())
            update.bindText(2, assetId)
            try update.step()

            let select = try database.prepare("SELECT fail_count FROM outgoing WHERE asset_id = ?")
            select.bindText(1, assetId)
            guard try select.step() else { return 0 }
            return Int(select.columnInt64(0))
        }
    }

    func stats() throws -> OutgoingStats {
        return try withDatabase { database in
            let totalStatement = try database.prepare("""
            SELECT COUNT(*), COALESCE(SUM(size), 0) FROM outgoing
            """)
            let totalFiles: Int
            let totalBytes: Int64
            if try totalStatement.step() {
                totalFiles = Int(totalStatement.columnInt64(0))
                totalBytes = totalStatement.columnInt64(1)
            } else {
                totalFiles = 0
                totalBytes = 0
            }

            let doneStatement = try database.prepare("""
            SELECT COUNT(*), COALESCE(SUM(size), 0) FROM outgoing WHERE state IN ('done', 'present')
            """)
            let doneFiles: Int
            let doneBytes: Int64
            if try doneStatement.step() {
                doneFiles = Int(doneStatement.columnInt64(0))
                doneBytes = doneStatement.columnInt64(1)
            } else {
                doneFiles = 0
                doneBytes = 0
            }

            let pendingStatement = try database.prepare("""
            SELECT COUNT(*) FROM outgoing WHERE content_id IS NULL OR state IN ('need_upload', 'uploading')
            """)
            var pendingFiles = 0
            if try pendingStatement.step() {
                pendingFiles = Int(pendingStatement.columnInt64(0))
            }

            let hashedStatement = try database.prepare("""
            SELECT COUNT(*) FROM outgoing WHERE content_id IS NOT NULL
            """)
            var indexedFiles = 0
            if try hashedStatement.step() {
                indexedFiles = Int(hashedStatement.columnInt64(0))
            }

            return OutgoingStats(
                totalFiles: totalFiles,
                doneFiles: doneFiles,
                totalBytes: totalBytes,
                doneBytes: doneBytes,
                pendingFiles: pendingFiles,
                indexedFiles: indexedFiles
            )
        }
    }

    // MARK: transfer_journal（仅 UI/崩溃清理，不参与偏移计算）

    func upsertJournal(_ record: JournalRecord) throws {
        try withDatabase { database in
            let statement = try database.prepare("""
            INSERT OR REPLACE INTO transfer_journal(content_id, device, name, size, received, started_at, updated_at)
            VALUES(?, ?, ?, ?, ?, ?, ?)
            """)
            statement.bindText(1, record.contentId.hex)
            statement.bindText(2, record.device)
            statement.bindText(3, record.name)
            statement.bindInt64(4, record.size)
            statement.bindInt64(5, record.received)
            statement.bindInt64(6, record.startedAt)
            statement.bindInt64(7, record.updatedAt)
            try statement.step()
        }
    }

    func updateJournalProgress(id: ContentId, received: Int64) throws {
        try withDatabase { database in
            let statement = try database.prepare("UPDATE transfer_journal SET received = ?, updated_at = ? WHERE content_id = ?")
            statement.bindInt64(1, received)
            statement.bindInt64(2, Proto.nowMs())
            statement.bindText(3, id.hex)
            try statement.step()
        }
    }

    func deleteJournal(id: ContentId) throws {
        try withDatabase { database in
            let statement = try database.prepare("DELETE FROM transfer_journal WHERE content_id = ?")
            statement.bindText(1, id.hex)
            try statement.step()
        }
    }

    func journalRecords() throws -> [JournalRecord] {
        return try withDatabase { database in
            let statement = try database.prepare("""
            SELECT content_id, device, name, size, received, started_at, updated_at
            FROM transfer_journal ORDER BY updated_at ASC
            """)
            var records: [JournalRecord] = []
            while try statement.step() {
                guard let idText = statement.columnText(0), let id = ContentId(hex: idText) else { continue }
                let device = statement.columnText(1) ?? ""
                let name = statement.columnText(2) ?? ""
                let size = statement.columnInt64(3)
                let received = statement.columnInt64(4)
                let startedAt = statement.columnInt64(5)
                let updatedAt = statement.columnInt64(6)
                records.append(JournalRecord(
                    contentId: id,
                    device: device,
                    name: name,
                    size: size,
                    received: received,
                    startedAt: startedAt,
                    updatedAt: updatedAt
                ))
            }
            return records
        }
    }

    // MARK: live_pairs（配对资源暂存）

    /// 记录配对资源已到达的一侧。
    /// 同组已有行时只更新对应列并保留 `created_at`；返回写入后的完整行，方便调用方判断是否两条齐了。
    @discardableResult
    func recordLivePairComponent(groupId: String, isVideo: Bool, path: String) throws -> LivePairRecord {
        return try withDatabase { database in
            let insert = try database.prepare("""
            INSERT INTO live_pairs(group_id, still_path, video_path, created_at)
            VALUES(?, ?, ?, ?)
            ON CONFLICT(group_id) DO UPDATE SET
                still_path = CASE WHEN excluded.still_path IS NOT NULL
                                  THEN excluded.still_path ELSE live_pairs.still_path END,
                video_path = CASE WHEN excluded.video_path IS NOT NULL
                                  THEN excluded.video_path ELSE live_pairs.video_path END
            """)
            insert.bindText(1, groupId)
            if isVideo {
                insert.bindNull(2)
                insert.bindText(3, path)
            } else {
                insert.bindText(2, path)
                insert.bindNull(3)
            }
            insert.bindInt64(4, Proto.nowMs())
            try insert.step()

            let select = try database.prepare("""
            SELECT group_id, still_path, video_path, created_at FROM live_pairs WHERE group_id = ? LIMIT 1
            """)
            select.bindText(1, groupId)
            guard try select.step(), let record = Store.livePairRecord(from: select) else {
                throw StoreError.sqlite("配对记录写入后无法读回：\(groupId)")
            }
            return record
        }
    }

    /// 创建时间早于 cutoff 的记录；用于"只到一个且超过 10 分钟"的兜底清扫。
    func livePairRecords(createdAtBefore cutoff: Int64) throws -> [LivePairRecord] {
        return try withDatabase { database in
            let statement = try database.prepare("""
            SELECT group_id, still_path, video_path, created_at
            FROM live_pairs WHERE created_at > 0 AND created_at <= ?
            ORDER BY created_at ASC
            """)
            statement.bindInt64(1, cutoff)
            var records: [LivePairRecord] = []
            while try statement.step() {
                if let record = Store.livePairRecord(from: statement) {
                    records.append(record)
                }
            }
            return records
        }
    }

    /// 显式覆盖两列；两者都为 nil 时删除该行。
    func updateLivePairPaths(groupId: String, stillPath: String?, videoPath: String?) throws {
        try withDatabase { database in
            if stillPath == nil && videoPath == nil {
                let delete = try database.prepare("DELETE FROM live_pairs WHERE group_id = ?")
                delete.bindText(1, groupId)
                try delete.step()
                return
            }
            let statement = try database.prepare("""
            UPDATE live_pairs SET still_path = ?, video_path = ? WHERE group_id = ?
            """)
            if let stillPath = stillPath {
                statement.bindText(1, stillPath)
            } else {
                statement.bindNull(1)
            }
            if let videoPath = videoPath {
                statement.bindText(2, videoPath)
            } else {
                statement.bindNull(2)
            }
            statement.bindText(3, groupId)
            try statement.step()
        }
    }

    func deleteLivePair(groupId: String) throws {
        try withDatabase { database in
            let statement = try database.prepare("DELETE FROM live_pairs WHERE group_id = ?")
            statement.bindText(1, groupId)
            try statement.step()
        }
    }

    // MARK: settings

    func getSetting(_ key: String) throws -> String? {
        return try withDatabase { database in
            let statement = try database.prepare("SELECT value FROM settings WHERE key = ? LIMIT 1")
            statement.bindText(1, key)
            guard try statement.step() else { return nil }
            return statement.columnText(0)
        }
    }

    func setSetting(_ key: String, value: String) throws {
        try withDatabase { database in
            let statement = try database.prepare("""
            INSERT OR REPLACE INTO settings(key, value) VALUES(?, ?)
            """)
            statement.bindText(1, key)
            statement.bindText(2, value)
            try statement.step()
        }
    }

    // MARK: 行映射

    private static func contentRecord(from statement: SQLiteStatement) -> ContentRecord? {
        guard let idText = statement.columnText(0), let id = ContentId(hex: idText) else {
            return nil
        }
        return ContentRecord(
            id: id,
            size: statement.columnInt64(1),
            mediaId: statement.columnText(2),
            path: statement.columnText(3),
            captured: statement.columnInt64(4)
        )
    }

    private static func livePairRecord(from statement: SQLiteStatement) -> LivePairRecord? {
        guard let groupId = statement.columnText(0) else { return nil }
        let stillPath = statement.columnText(1)
        let videoPath = statement.columnText(2)
        return LivePairRecord(
            groupId: groupId,
            stillPath: (stillPath?.isEmpty ?? true) ? nil : stillPath,
            videoPath: (videoPath?.isEmpty ?? true) ? nil : videoPath,
            createdAt: statement.columnInt64(3)
        )
    }

    private static func outgoingRecord(from statement: SQLiteStatement) -> OutgoingRecord? {
        guard let assetId = statement.columnText(0) else { return nil }
        var contentId: ContentId?
        if let text = statement.columnText(3) {
            contentId = ContentId(hex: text)
        }
        return OutgoingRecord(
            assetId: assetId,
            size: statement.columnInt64(1),
            mtime: statement.columnInt64(2),
            contentId: contentId,
            state: OutgoingState.parse(statement.columnText(4) ?? "pending"),
            failCount: Int(statement.columnInt64(5)),
            stagedPath: statement.columnText(6)
        )
    }
}

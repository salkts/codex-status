import Foundation
import SQLite3

struct ThreadIndexEntry {
    let id: String
    let rolloutPath: String
    let touchedAtMs: Double
    let title: String?
    let cwd: String?
    let threadSource: String?
    let archivedAtMs: Double?
}

// Confined to the serial state queue. No statement outlives its read.
final class ThreadIndex {
    private let path: String
    private var database: OpaquePointer?
    private var recent: (version: Int64, cutoff: Double, entries: [ThreadIndexEntry])?

    init(path: String) {
        self.path = path
    }

    deinit {
        sqlite3_close(database)
    }

    private func connection() -> OpaquePointer? {
        if let database {
            var moved: Int32 = 0
            if sqlite3_file_control(database, "main", SQLITE_FCNTL_HAS_MOVED, &moved) == SQLITE_OK, moved == 0 {
                return database
            }
            sqlite3_close(database)
            self.database = nil
            recent = nil
        }

        var handle: OpaquePointer?
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            return nil
        }
        database = handle
        return handle
    }

    private func dataVersion(_ db: OpaquePointer) -> Int64? {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "PRAGMA data_version", -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return sqlite3_column_int64(statement, 0)
    }

    func recentEntries(since date: Date) -> [ThreadIndexEntry] {
        guard let db = connection(), let version = dataVersion(db) else { return [] }
        let cutoff = (date.timeIntervalSince1970 * 1000).rounded(.towardZero)
        // A later cutoff can only remove rows from the end of the same top 24.
        if let recent, recent.version == version, cutoff >= recent.cutoff {
            guard let last = recent.entries.last, last.touchedAtMs < cutoff else { return recent.entries }
            return Array(recent.entries.prefix { $0.touchedAtMs >= cutoff })
        }

        // Filter on the three indexed columns first. Filtering on the computed
        // maximum forces a full scan every time Codex commits a change.
        let query = """
        select id, rollout_path,
               max(coalesce(updated_at_ms, 0), coalesce(recency_at_ms, 0),
                   case when archived = 1 then coalesce(archived_at, 0) * 1000 else 0 end) as touched_at_ms,
               title, cwd, thread_source, case when archived = 1 then archived_at * 1000 end
        from threads
        where (updated_at_ms >= ?1 or recency_at_ms >= ?1
               or (archived = 1 and archived_at * 1000 >= ?1)) and rollout_path <> ''
        order by touched_at_ms desc, rowid
        limit 24
        """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK,
              sqlite3_bind_double(statement, 1, cutoff) == SQLITE_OK else { return [] }

        func text(_ column: Int32) -> String? {
            sqlite3_column_text(statement, column).map { String(cString: $0) }
        }

        var entries: [ThreadIndexEntry] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                guard let id = text(0), let path = text(1) else { return [] }
                entries.append(ThreadIndexEntry(
                    id: id,
                    rolloutPath: path,
                    touchedAtMs: sqlite3_column_double(statement, 2),
                    title: text(3),
                    cwd: text(4),
                    threadSource: text(5),
                    archivedAtMs: sqlite3_column_type(statement, 6) == SQLITE_NULL
                        ? nil : sqlite3_column_double(statement, 6)
                ))
            case SQLITE_DONE:
                recent = (version, cutoff, entries)
                return entries
            default:
                return []
            }
        }
    }

    func rolloutPath(forThreadId threadId: String) -> String? {
        guard let db = connection() else { return nil }
        let query = "select rollout_path from threads where id = ?1 and rollout_path <> '' limit 1"
        let path = threadId.withCString { id -> String? in
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK,
                  sqlite3_bind_text(statement, 1, id, -1, nil) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_ROW,
                  let value = sqlite3_column_text(statement, 0) else { return nil }
            return String(cString: value).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let path, !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return nil }
        return path
    }
}

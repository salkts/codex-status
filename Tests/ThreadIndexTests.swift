import Foundation
import SQLite3

func testThreadIndex() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: root) }
    let path = root.appendingPathComponent("threads.sqlite").path
    let rollout = root.appendingPathComponent("it's here.jsonl")
    let quotedPath = rollout.path.replacingOccurrences(of: "'", with: "''")
    let index = ThreadIndex(path: path)
    func entries(_ seconds: Double) -> [ThreadIndexEntry] {
        index.recentEntries(since: Date(timeIntervalSince1970: seconds))
    }

    precondition(entries(0).isEmpty && index.rolloutPath(forThreadId: "missing") == nil)
    precondition(!files.fileExists(atPath: path))

    var writer: OpaquePointer?
    precondition(sqlite3_open(path, &writer) == SQLITE_OK)
    defer { sqlite3_close(writer) }
    func execute(_ sql: String) {
        let status = sqlite3_exec(writer, sql, nil, nil, nil)
        precondition(status == SQLITE_OK, String(cString: sqlite3_errmsg(writer)))
    }
    let schema = """
    create table threads (
        id text primary key, rollout_path text, updated_at_ms integer, recency_at_ms integer,
        archived integer, archived_at integer, title text, cwd text, thread_source text
    );
    """
    precondition(entries(0).isEmpty)
    execute(schema + """
    insert into threads values
        ('a''b', '  \(quotedPath)  ', 1000, null, 1, 8, 'Archive', '/test', 'side'),
        ('recency', 'r', 4000, 7000, 0, 5, null, null, null),
        ('updated', 'u', 6000, null, 0, null, null, null, null),
        ('zero', 'z', 0, null, 0, null, null, null, null),
        ('empty', '', 9000, null, 0, null, null, null, null),
        ('missing', null, 9000, null, 0, null, null, null, null);
    """)

    let rows = entries(6.0009)
    precondition(rows.map(\.id) == ["a'b", "recency", "updated"])
    precondition(rows.map(\.touchedAtMs) == [8000, 7000, 6000])
    // An unarchived thread may retain an obsolete archive timestamp.
    precondition(rows.map(\.archivedAtMs) == [8000, nil, nil])
    precondition(rows[0].rolloutPath == "  \(rollout.path)  ")
    precondition(rows[0].title == "Archive" && rows[0].cwd == "/test" && rows[0].threadSource == "side")
    precondition(rows[1].title == nil && rows[1].cwd == nil && rows[1].threadSource == nil)
    precondition(entries(7).map(\.id) == ["a'b", "recency"])
    precondition(entries(9).isEmpty)
    precondition(entries(0).last?.id == "zero")

    precondition(index.rolloutPath(forThreadId: "a'b") == nil)
    try Data().write(to: rollout)
    precondition(index.rolloutPath(forThreadId: "a'b") == rollout.path)
    precondition(index.rolloutPath(forThreadId: "' or 1=1 --") == nil)
    execute("begin exclusive")
    precondition(entries(0).isEmpty && index.rolloutPath(forThreadId: "a'b") == nil)
    execute("commit")
    precondition(entries(0).count == 4 && index.rolloutPath(forThreadId: "a'b") == rollout.path)

    // Swap the file without letting the reader observe a missing path.
    precondition(sqlite3_close(writer) == SQLITE_OK)
    let replacement = path + ".new"
    precondition(sqlite3_open(replacement, &writer) == SQLITE_OK)
    execute(schema + "insert into threads (id, rollout_path, archived, archived_at) values ('new', '\(quotedPath)', 1, 10)")
    precondition(sqlite3_close(writer) == SQLITE_OK)
    writer = nil
    precondition(rename(replacement, path) == 0)
    precondition(entries(0).map(\.id) == ["new"])
    precondition(index.rolloutPath(forThreadId: "a'b") == nil)

    precondition(sqlite3_open(path, &writer) == SQLITE_OK)
    execute("""
    pragma journal_mode = wal;
    create index idx_threads_updated_at_ms on threads(updated_at_ms);
    create index idx_threads_recency_at_ms on threads(recency_at_ms);
    create index idx_threads_archived on threads(archived);
    with recursive n(i) as (select 1 union all select i+1 from n where i<30)
    insert into threads (id, rollout_path, updated_at_ms) select i, 'r', i*1000+10000 from n;
    """)
    precondition(entries(0).map(\.id) == (7...30).reversed().map(String.init))
    precondition(index.rolloutPath(forThreadId: "new") == rollout.path)
    execute("begin; update threads set archived_at = 41, rollout_path = '\(quotedPath).missing' where id = 'new'")
    precondition(entries(0).first?.id == "30")
    precondition(index.rolloutPath(forThreadId: "new") == rollout.path)
    execute("commit")
    precondition(entries(0).first?.id == "new")
    precondition(index.rolloutPath(forThreadId: "new") == nil)
    execute("delete from threads")
    var frames: Int32 = -1
    precondition(sqlite3_wal_checkpoint_v2(writer, "main", SQLITE_CHECKPOINT_TRUNCATE, &frames, nil) == SQLITE_OK)
    precondition(frames == 0 && entries(0).isEmpty)
}

import Foundation
import SQLite3

func testActivitySource() throws {
    let files = FileManager.default
    let suite = "ActivitySourceTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    let root = files.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
    let sessions = root.appendingPathComponent("sessions")
    try files.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? files.removeItem(at: root)
    }
    let iso = ISO8601DateFormatter()
    func time(_ offset: Int) -> Date { Date(timeIntervalSince1970: Double(1_700_000_000 + offset)) }
    func event(_ type: String, _ turn: String, _ offset: Int) -> String {
        let stamp = iso.string(from: time(offset))
        return #"{"timestamp":"\#(stamp)","type":"event_msg","payload":{"type":"\#(type)","turn_id":"\#(turn)"}}"# + "\n"
    }
    func append(_ url: URL, _ lines: String, modified: Int) throws {
        if !files.fileExists(atPath: url.path) { try Data().write(to: url) }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(lines.utf8))
        try handle.close()
        try files.setAttributes([.modificationDate: time(modified)], ofItemAtPath: url.path)
    }

    let parent = sessions.appendingPathComponent("parent.jsonl")
    let side = sessions.appendingPathComponent("side.jsonl")
    let worker = sessions.appendingPathComponent("worker.jsonl")
    let compressed = sessions.appendingPathComponent("past.jsonl.zst")
    try append(compressed, "binary", modified: -1)
    try append(parent, event("task_started", "parent", -1800), modified: -1500)
    try append(side, #"{"type":"session_meta","payload":{"id":"main"}}"# + "\n" +
               event("task_started", "side", -1200), modified: -900)
    try append(worker, event("task_started", "review", -1000), modified: -900)
    var db: OpaquePointer?
    precondition(sqlite3_open(root.appendingPathComponent("state_5.sqlite").path, &db) == SQLITE_OK)
    defer { sqlite3_close(db) }
    func execute(_ sql: String) {
        let result = sqlite3_exec(db, sql, nil, nil, nil)
        precondition(result == SQLITE_OK, String(cString: sqlite3_errmsg(db)))
    }
    let touched = Int(time(-900).timeIntervalSince1970) * 1000
    execute("""
    create table threads (id, rollout_path, updated_at_ms, recency_at_ms, archived, archived_at, title, cwd, thread_source);
    insert into threads values
        ('compressed', '\(compressed.path)', \(touched), null, 0, null, 'Old', null, null),
        ('main', '\(parent.path)', \(touched), null, 0, null, 'Parent title', null, null),
        ('worker', '\(worker.path)', \(touched), null, 0, \(Int(time(-950).timeIntervalSince1970)), 'Review', null, 'subagent');
    """)
    let processes = root.appendingPathComponent("process_manager/chat_processes.json")
    try files.createDirectory(at: processes.deletingLastPathComponent(), withIntermediateDirectories: true)
    func command(started: Int) throws {
        let row: [String: Any] = ["conversationId": "main", "osPid": 42, "chatTitle": "Shell",
                                  "startedAtMs": time(started).timeIntervalSince1970 * 1000]
        try JSONSerialization.data(withJSONObject: [row]).write(to: processes, options: .atomic)
    }
    try command(started: -900)

    let queue = DispatchQueue(label: "test.activity-source")
    let source = ActivitySource(root: root, queue: queue, defaults: defaults, onChange: {})
    func poll(_ offset: Int, alive: Bool = true, running: Bool = false,
              dismissed: [String: Date] = [:]) -> (status: StatusSnapshot, rows: [UsageSession]) {
        queue.sync {
            source.snapshot(now: time(offset), codexRunning: running, dismissed: dismissed, isAlive: { alive && $0 == 42 })
        }
    }

    // The newer side log owns the timer, but the indexed parent supplies its title.
    precondition(poll(-1, alive: false).status.activeItems.map(\.id) == ["main", "worker"])
    precondition(poll(0, alive: false, running: true).status.kind == .running)
    let live = poll(0).status
    precondition(live.kind == .command && live.activeItems.map(\.title) == ["Parent title"])
    precondition(live.activeItems.first?.startedAt == time(-1200))

    // Completion beats the still-live PID. Archiving stops the worker without a completion flash.
    try append(side, event("task_complete", "side", 1), modified: 1)
    execute("update threads set archived = 1, archived_at = \(Int(time(1).timeIntervalSince1970)) where id = 'worker'")
    let done = poll(1)
    precondition(done.status.kind == .completed && done.status.activeItems.map(\.id) == ["main"])
    precondition(done.status.activeItems.first?.completedAt == time(1))
    precondition(done.rows.sorted { $0.threadId < $1.threadId } == [
        UsageSession(threadId: "main", turnId: "side", sourceType: "main",
                     startedAt: time(-1200), completedAt: time(1), completionReason: "completed"),
        UsageSession(threadId: "worker", turnId: "review", sourceType: "subagent",
                     startedAt: time(-1000), completedAt: time(1), completionReason: "stopped")
    ])
    precondition(poll(1, dismissed: ["main#side": time(1)]).status.kind == .idle)
    try append(side, event("task_complete", "side", 2), modified: 2)
    precondition(poll(2, dismissed: ["main#side": time(1)]).status.kind == .idle)
    try command(started: 3)
    let newer = poll(3).status
    precondition(newer.kind == .command && newer.activeItems.map(\.title) == ["Shell"])
    try files.removeItem(at: processes)
    precondition(poll(11).status.kind == .completed && poll(12).status.kind == .idle)

    // Two turn boundaries between polls must not lose usage or carry the old timer forward.
    try append(side, event("task_started", "short", 12), modified: 12)
    precondition(poll(12).status.activeItems.first?.startedAt == time(12))
    try append(side, event("task_complete", "short", 311) + event("task_started", "next", 312), modified: 312)
    try append(root.appendingPathComponent("session_index.jsonl"),
               #"{"id":"main","thread_name":"Renamed"}"# + "\n", modified: 312)
    let next = poll(312)
    precondition(next.status.kind == .command && next.status.activeItems.map(\.title) == ["Renamed"])
    precondition(next.status.activeItems.first?.startedAt == time(312))
    precondition(next.rows.filter { $0.turnId == "short" }.map(\.durationSeconds) == [299])
    try append(side, event("task_complete", "next", 612), modified: 612)
    precondition(poll(612, dismissed: ["main#side": time(1)]).status.kind == .completed)
    try append(side, event("task_started", "brief", 613) + event("task_complete", "brief", 912), modified: 912)
    let brief = poll(912)
    precondition(brief.status.kind == .idle && brief.rows.contains { $0.turnId == "brief" && $0.durationSeconds == 299 })

    // Side logs may omit both the project name and subagent source.
    try files.removeItem(at: root.appendingPathComponent("session_index.jsonl"))
    execute("update threads set title = null, cwd = '/fixture/Project', thread_source = 'subagent' where id = 'main'")
    try append(side, event("task_started", "delegated", 913), modified: 913)
    precondition(poll(913).status.activeItems.map(\.title) == ["Project"])
    try append(side, event("task_complete", "delegated", 1213), modified: 1213)
    let delegated = poll(1213)
    precondition(delegated.status.kind == .idle)
    precondition(delegated.rows.first { $0.turnId == "delegated" }?.sourceType == "subagent")

    // Parallel commands remain independently visible until a rollout takes over.
    let parallel = [1214, 1215].map {
        ["conversationId": "main", "osPid": 42, "startedAtMs": time($0).timeIntervalSince1970 * 1000] as [String: Any]
    }
    try JSONSerialization.data(withJSONObject: parallel).write(to: processes, options: .atomic)
    precondition(poll(1215).status.activeItems.map(\.startedAt) == [time(1214), time(1215)])
    try append(side, event("task_started", "takeover", 1216), modified: 1216)
    precondition(poll(1216).status.activeItems.map(\.startedAt) == [time(1216)])

    // Two rolls sharing the same thread can end independently.
    try append(parent, event("task_complete", "parent", 1217), modified: 1217)
    try append(side, event("task_complete", "takeover", 1218), modified: 1218)
    let outcomes = Set(poll(1218).rows.compactMap(\.turnId))
    precondition(outcomes.isSuperset(of: ["parent", "takeover"]))
    let stopped = #"{"type":"event_msg","payload":{"type":"turn_aborted","turn_id":"lost"}}"# + "\n"
    try append(side, event("task_started", "lost", 1220) + stopped, modified: 1221)
    try command(started: 1220)
    let stoppedPoll = poll(1222)
    precondition(stoppedPoll.status.kind == .idle && !stoppedPoll.rows.contains { $0.turnId == "lost" })
}

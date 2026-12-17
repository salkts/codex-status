import Foundation
import SQLite3

func testUsageMaintenance() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let file = root.appendingPathComponent("session.jsonl")
    let dbURL = root.appendingPathComponent("state.sqlite")
    let ledger = UsageLedger(url: root.appendingPathComponent("usage.json"))
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let calendarDay = 86_400.0
    let formatter = ISO8601DateFormatter()
    func session(_ id: String, _ start: TimeInterval, _ end: TimeInterval, _ reason: String = "completed") -> UsageSession {
        UsageSession(threadId: "thread", turnId: id, sourceType: "main",
                     startedAt: now + start, completedAt: now + end, completionReason: reason)
    }
    func event(_ type: String, _ id: String, _ offset: TimeInterval) -> String {
        let ts = formatter.string(from: now + offset)
        return #"{"timestamp":"\#(ts)","type":"event_msg","payload":{"type":"\#(type)","turn_id":"\#(id)"}}"# + "\n"
    }
    let daysAgo = -2 * calendarDay
    let log = #"{"type":"session_meta","payload":{"id":"thread"}}"# + "\n"
        + event("task_started", "missed", daysAgo - 60) + event("task_complete", "missed", daysAgo)
        + event("task_started", "corrected", -100) + event("task_complete", "corrected", -61)
        + event("task_started", "archived", -60)
    try Data(log.utf8).write(to: file)
    try fm.setAttributes([.modificationDate: now], ofItemAtPath: file.path)

    var db: OpaquePointer?
    precondition(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
    defer { sqlite3_close(db) }
    let query = "create table threads (id, rollout_path); insert into threads values ('thread','\(file.path)')"
    precondition(sqlite3_exec(db, query, nil, nil, nil) == SQLITE_OK)
    let index = ThreadIndex(path: dbURL.path)
    try ledger.record([], now: now - 7 * calendarDay)
    try ledger.record([session("corrected", -100, -60), session("archived", -25, -15, "stopped")], now: now)
    let baseline = ledger.store!
    let scan = UsageMaintenance(recent: [file], store: baseline, index: index, now: now)
    // A live completion arrives while the background scan still knows only the old archive.
    try ledger.record([session("archived", -40, -1)], now: now)
    try ledger.record(scan.run(), now: now, recovering: baseline)
    let refreshed = ledger.store!
    precondition(refreshed.sessions.count == 3)
    precondition(refreshed.sessions.contains(session("missed", daysAgo - 60, daysAgo)))
    precondition(refreshed.sessions.contains(session("corrected", -100, -61)))
    precondition(refreshed.sessions.contains(session("archived", -60, -1)))
    precondition(refreshed.stats(window: .all, source: .all, now: now).totalDurationSeconds == 158)
    precondition(refreshed.stats(window: .twentyFourHours, source: .all, now: now).totalDurationSeconds == 98)

    try fm.setAttributes([.modificationDate: now - calendarDay - 1], ofItemAtPath: file.path)
    let stale = UsageMaintenance(recent: [file], store: refreshed, index: index, now: now)
    precondition(stale.run().isEmpty)
}

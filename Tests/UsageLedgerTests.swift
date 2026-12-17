import Foundation

func testUsageLedger() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: root) }
    let url = root.appendingPathComponent("usage.json")
    let zone = TimeZone(identifier: "America/New_York")!
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    func midnight(_ month: Int, _ day: Int) -> Date {
        calendar.date(from: DateComponents(year: 2024, month: month, day: day))!
    }
    func turn(_ id: String, _ end: Date, _ seconds: TimeInterval, _ source: String = "main") -> UsageSession {
        UsageSession(threadId: "thread", turnId: id, sourceType: source,
                     startedAt: end.addingTimeInterval(-seconds), completedAt: end, completionReason: "completed")
    }
    func persisted() throws -> UsageStore {
        try JSONDecoder().decode(UsageStore.self, from: Data(contentsOf: url))
    }

    // Replace the cached store without changing its size or modification date.
    let tracking = midnight(1, 1), start = midnight(1, 3)
    try UsageLedger(url: url).record([], now: tracking, zone: zone)
    let initial = UsageStore(trackingStartedAt: tracking, importStartedAt: tracking, sessions: [], dailyRollups: [])
    try JSONEncoder().encode(initial).write(to: url, options: .atomic)
    try files.setAttributes([.modificationDate: tracking], ofItemAtPath: url.path)
    let ledger = UsageLedger(url: url)
    try ledger.record([], now: tracking, zone: zone)
    let original = FileStamp(url.path)!
    let seed = UsageStore(trackingStartedAt: tracking, importStartedAt: start, sessions: [], dailyRollups: [])
    try JSONEncoder().encode(seed).write(to: url, options: .atomic)
    try files.setAttributes([.modificationDate: tracking], ofItemAtPath: url.path)
    let replacement = FileStamp(url.path)!
    precondition(original.size == replacement.size && original.modifiedAt == replacement.modifiedAt)

    let retention = midnight(1, 11)
    let boundary = turn("boundary", retention, 45)
    let old = [turn("before", start - 1, 60), turn("import", start, 55),
               turn("expired", retention - 1, 50, "subagent"), boundary]
    try ledger.record(old, now: retention, zone: zone, recovering: ledger.store)
    precondition(ledger.store?.sessions.count == 3)

    // March 10 lasts 23 hours. The rolling cutoff is March 9 at 23:00 local.
    let now = midnight(3, 11), week = midnight(3, 5), month = midnight(2, 11)
    try ledger.record([], now: now, zone: zone)
    let compacted = try persisted()
    precondition(compacted.sessions == [boundary])
    let recent = [
        turn("short", now, 4.99), turn("minimum", now, 5),
        turn("24h", now - 86_400, 10, "subagent"), turn("outside", now - 86_401, 15),
        turn("week", week, 20, "subagent"), turn("move", week - 1, 25),
        turn("month", month, 30, "subagent"), turn("older", month - 1, 35),
        turn("60d", midnight(1, 12), 40, "subagent")
    ]
    try ledger.record(recent, now: now, zone: zone)
    let stamp = FileStamp(url.path)!
    try ledger.record(recent + old, now: now, zone: zone)
    precondition(FileStamp(url.path) == stamp, "Replaying unchanged or expired turns rewrote the store")
    let snapshot = try persisted()
    precondition(snapshot.trackingStartedAt == tracking && snapshot.importStartedAt == start)

    func check(_ store: UsageStore, _ window: UsageWindow, _ main: [Int], _ sub: [Int], line: UInt = #line) {
        for (source, durations) in [(UsageSourceFilter.main, main), (.subagent, sub), (.all, main + sub)] {
            let stats = store.stats(window: window, source: source, now: now, zone: zone)
            let total = durations.reduce(0, +)
            let average = durations.isEmpty ? 0 : total / durations.count
            precondition(stats.turnsCompleted == durations.count && stats.totalDurationSeconds == total &&
                         stats.longestDurationSeconds == (durations.max() ?? 0) && stats.averageDurationSeconds == average,
                         "\(window) / \(source): \(stats), expected durations \(durations)", line: line)
        }
    }
    check(compacted, .twentyFourHours, [], [])
    check(snapshot, .twentyFourHours, [5], [10])
    check(snapshot, .sevenDays, [5, 15], [10, 20])
    check(snapshot, .thirtyDays, [5, 15, 25], [10, 20, 30])
    check(snapshot, .sixtyDays, [5, 15, 25, 35], [10, 20, 30, 40])
    check(snapshot, .all, [5, 15, 25, 35, 45, 55], [10, 20, 30, 40, 50])

    // Move the old day's longest turn across midnight, retaining its earlier start.
    let moved = turn("move", week + 5, 5, "subagent")
    try ledger.record([turn("stay", week - 10, 8), moved], now: now, zone: zone)
    let corrected = try persisted()
    check(corrected, .sevenDays, [5, 15], [10, 20, 31])
    check(corrected, .thirtyDays, [5, 15, 8], [10, 20, 30, 31])
    try ledger.record([turn("move", week + 5, 32), turn("move", week - 1, 25)],
                      now: now, zone: zone, recovering: ledger.store)
    let repaired = try persisted()
    let matches = repaired.sessions.filter { $0.turnId == "move" }
    precondition(matches == [turn("move", week + 5, 32, "subagent")])
    check(repaired, .all, [5, 15, 8, 35, 45, 55], [10, 20, 32, 30, 40, 50])

    let corrupt = Data("{".utf8)
    try corrupt.write(to: url)
    for reader in [ledger, UsageLedger(url: url)] {
        do {
            try reader.record([turn("new", now, 12)], now: now, zone: zone)
            preconditionFailure("Accepted a corrupt store")
        } catch {
            let bytes = try Data(contentsOf: url)
            precondition(bytes == corrupt, "Overwrote a corrupt store")
        }
    }

    // A clock rollback or a move west must not reopen a day already pruned on disk.
    try files.removeItem(at: url)
    let history = UsageLedger(url: url)
    let expired = turn("retired", retention - 1, 50)
    try history.record([], now: tracking, zone: zone)
    try history.record([expired], now: retention, zone: zone)
    precondition(history.store?.sessions == [expired])
    try history.record([], now: now, zone: zone)
    let pruned = try persisted()
    precondition(pruned.sessions.isEmpty)
    check(pruned, .all, [50], [])
    for (time, local) in [(now - 1, zone), (now, TimeZone(identifier: "America/Los_Angeles")!)] {
        try UsageLedger(url: url).record([expired], now: time, zone: local, recovering: pruned)
        let replayed = try persisted()
        precondition(replayed.sessions.isEmpty, "Reimported a pruned turn")
        check(replayed, .all, [50], [])
    }

    // A summary-only day must stay closed even across a restart with no
    // detailed turns on that day. In the west the day lasts three hours longer.
    let west = TimeZone(identifier: "America/Los_Angeles")!
    let nearMidnight = turn("west", retention + 60, 100)
    try JSONEncoder().encode(pruned).write(to: url, options: .atomic)
    try UsageLedger(url: url).record([nearMidnight], now: now - 1, zone: west)
    let reopen = UsageLedger(url: url)
    try reopen.record([turn("fresh", now, 10)], now: now, zone: west)
    check(reopen.store!, .all, [50, 10], [])

    // A summary without an absolute cutoff still excludes a replay even if
    // a time zone shift moves the expired turn into the next local day.
    var summary = pruned
    summary.detailCutoff = nil
    for (time, local) in [(now - 1, zone), (now, TimeZone(secondsFromGMT: 0)!)] {
        try JSONEncoder().encode(summary).write(to: url, options: .atomic)
        let replay = UsageLedger(url: url)
        try replay.record([expired], now: time, zone: local)
        precondition(replay.store!.sessions.isEmpty)
        check(replay.store!, .all, [50], [])
    }

    // In Santiago the first hour of Sep 8 is skipped. July 10 still starts
    // at midnight and its two turns must stay together after reopening.
    try files.removeItem(at: url)
    var chile = calendar
    chile.timeZone = TimeZone(identifier: "America/Santiago")!
    let july = chile.date(from: DateComponents(year: 2024, month: 7, day: 10))!
    let spring = chile.date(from: DateComponents(year: 2024, month: 9, day: 8, hour: 12))!
    let morning = [turn("early", july + 1800, 10), turn("late", july + 14400, 30)]
    let dst = UsageLedger(url: url)
    try dst.record([], now: july - 86400, zone: chile.timeZone)
    try dst.record([turn("expired", july - 100, 50)] + morning, now: july + 14400, zone: chile.timeZone)
    try dst.record([], now: spring, zone: chile.timeZone)
    let reloaded = UsageLedger(url: url)
    try reloaded.record(morning, now: spring, zone: chile.timeZone)
    precondition(reloaded.store!.sessions == morning)
    check(reloaded.store!, .all, [10, 30, 50], [])

    // The same instant is March 4 in New York but March 5 in UTC.
    try files.removeItem(at: url)
    let provisional = turn("zone", week - 1, 10)
    let final = turn("zone", week - 1, 50, "subagent")
    try UsageLedger(url: url).record([provisional], now: provisional.completedAt, zone: zone)
    let uncorrected = try persisted()
    check(uncorrected, .all, [10], [])
    check(uncorrected, .sevenDays, [], [])
    try UsageLedger(url: url).record([final], now: now, zone: TimeZone(secondsFromGMT: 0)!)
    var shifted = try persisted()
    precondition(shifted.sessions == [final])
    check(shifted, .all, [], [50])
    check(shifted, .sevenDays, [], [50])

    var repeated = shifted.dailyRollups[0]
    repeated.sessionsCount += 1
    repeated.totalDurationSeconds += 10
    shifted.dailyRollups.append(repeated)
    let duplicate = try JSONEncoder().encode(shifted)
    try duplicate.write(to: url, options: .atomic)
    let duplicateStamp = FileStamp(url.path)!
    do {
        try UsageLedger(url: url).record([turn("new", now, 12)], now: now, zone: zone)
        preconditionFailure("Accepted duplicate day/source rollups")
    } catch {
        let bytes = try Data(contentsOf: url)
        precondition(bytes == duplicate && FileStamp(url.path) == duplicateStamp,
                     "Overwrote duplicate day/source rollups")
    }
}

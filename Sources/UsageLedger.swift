import Foundation

enum UsageWindow: String, CaseIterable {
    case twentyFourHours, sevenDays, thirtyDays, sixtyDays, all

    var days: Int? {
        switch self {
        case .sevenDays: return 7
        case .thirtyDays: return 30
        case .sixtyDays: return 60
        case .twentyFourHours, .all: return nil
        }
    }
}

enum UsageSourceFilter: String, CaseIterable {
    case all, main, subagent

    func includes(_ source: String) -> Bool { self == .all || rawValue == source }
}

struct UsageSession: Codable, Equatable {
    let threadId: String
    let turnId: String?
    var sourceType: String
    var startedAt: Date
    let completedAt: Date
    let completionReason: String

    var isValid: Bool {
        !threadId.isEmpty && !sourceType.isEmpty && completedAt >= startedAt
            && startedAt >= .distantPast && completedAt <= .distantFuture
    }

    var durationSeconds: Int { Int(completedAt.timeIntervalSince(startedAt)) }
    var key: String {
        if let turnId { return "\(threadId)#\(turnId)" }
        return "\(threadId)#\(Int(startedAt.timeIntervalSince1970))#\(Int(completedAt.timeIntervalSince1970))#\(durationSeconds)"
    }
}

struct DailyUsageRollup: Codable, Equatable {
    let date: String
    let sourceType: String
    var sessionsCount: Int
    var totalDurationSeconds: Int
    var maxDurationSeconds: Int
}

struct UsageStats: Equatable {
    var turnsCompleted = 0
    var totalDurationSeconds = 0
    var longestDurationSeconds = 0
    var averageDurationSeconds: Int { turnsCompleted == 0 ? 0 : totalDurationSeconds / turnsCompleted }

    mutating func add(count: Int, total: Int, longest: Int) {
        turnsCompleted += count
        totalDurationSeconds += total
        longestDurationSeconds = max(longestDurationSeconds, longest)
    }
}

// The stored day is a local Gregorian calendar day. 24H is always exactly 86,400 seconds.
private func dayKey(_ date: Date, calendar: Calendar) -> String {
    let parts = calendar.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
}

struct UsageStore: Codable {
    let trackingStartedAt: Date
    let importStartedAt: Date?
    var sessions: [UsageSession]
    var dailyRollups: [DailyUsageRollup]
    var detailCutoff: Date?

    var earliestImport: Date {
        max(trackingStartedAt, importStartedAt ?? .distantPast, detailCutoff ?? .distantPast)
    }

    func stats(window: UsageWindow, source: UsageSourceFilter, now: Date = Date(),
               zone: TimeZone = .current) -> UsageStats {
        var result = UsageStats()
        if window == .twentyFourHours {
            let cutoff = now.addingTimeInterval(-86_400)
            for row in sessions where row.completedAt >= cutoff && row.completedAt <= now && source.includes(row.sourceType) {
                result.add(count: 1, total: row.durationSeconds, longest: row.durationSeconds)
            }
        } else {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let cutoff = window.days.map {
                dayKey(calendar.date(byAdding: .day, value: 1 - $0, to: calendar.startOfDay(for: now))!, calendar: calendar)
            } ?? ""
            for row in dailyRollups where row.date >= cutoff && source.includes(row.sourceType) {
                result.add(count: row.sessionsCount, total: row.totalDurationSeconds, longest: row.maxDurationSeconds)
            }
        }
        return result
    }

    // Validate the boundary before rebuilding local dates after travel. Once a
    // day has no details, its original counts, duration, and maximum are final.
    fileprivate mutating func reconcile(calendar: Calendar) throws -> Bool {
        let original = dailyRollups
        let originalCutoff = detailCutoff
        dailyRollups.sort { ($0.date, $0.sourceType) < ($1.date, $1.sourceType) }
        var total = UsageStats()
        var previous: DailyUsageRollup?
        for day in dailyRollups {
            guard day.sessionsCount > 0, day.totalDurationSeconds >= day.maxDurationSeconds,
                  day.maxDurationSeconds >= 0, day.sessionsCount < Int.max - total.turnsCompleted,
                  day.totalDurationSeconds < Int.max - total.totalDurationSeconds,
                  day.date != previous?.date || day.sourceType != previous?.sourceType else {
                throw CocoaError(.fileReadCorruptFile)
            }
            total.add(count: day.sessionsCount, total: day.totalDurationSeconds, longest: day.maxDurationSeconds)
            previous = day
        }
        var detailedCount = 0
        var recent: [String: UsageStats] = [:]
        while detailedCount < sessions.count, let day = dailyRollups.popLast() {
            detailedCount += day.sessionsCount
            recent[day.sourceType, default: UsageStats()].add(
                count: day.sessionsCount, total: day.totalDurationSeconds, longest: day.maxDurationSeconds
            )
        }
        guard detailedCount == sessions.count else { throw CocoaError(.fileReadCorruptFile) }

        // A day with no remaining IDs cannot safely accept another import.
        // Close it in the new local zone even if no retained rows overlap it.
        if let last = dailyRollups.last {
            let parts = last.date.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 3,
                  let day = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])),
                  dayKey(day, calendar: calendar) == last.date,
                  let end = calendar.dateInterval(of: .day, for: day)?.end else {
                throw CocoaError(.fileReadCorruptFile)
            }
            // Without an absolute boundary the original time zone is unknown.
            // The day ends last at UTC-12. Never exclude a known detailed turn.
            if detailCutoff == nil {
                var west = calendar
                west.timeZone = TimeZone(secondsFromGMT: -12 * 3600)!
                let nextDay = DateComponents(year: parts[0], month: parts[1], day: parts[2] + 1)
                guard let lastPossible = west.date(from: nextDay) else { throw CocoaError(.fileReadCorruptFile) }
                detailCutoff = min(lastPossible, sessions.lazy.map(\.completedAt).min() ?? .distantFuture)
            }
            detailCutoff = max(detailCutoff ?? .distantPast, end)
        }
        var details: [String: UsageStats] = [:]
        for row in sessions {
            details[row.sourceType, default: UsageStats()].add(
                count: 1, total: row.durationSeconds, longest: row.durationSeconds
            )
            add(row, day: dayKey(row.completedAt, calendar: calendar))
        }
        guard details == recent else { throw CocoaError(.fileReadCorruptFile) }
        dailyRollups.sort { ($0.date, $0.sourceType) < ($1.date, $1.sourceType) }
        return dailyRollups != original || detailCutoff != originalCutoff
    }

    /// Only the affected days change. Old summaries outlive their individual turns.
    fileprivate mutating func add(_ row: UsageSession, day: String) {
        if let i = dailyRollups.lastIndex(where: { $0.date == day && $0.sourceType == row.sourceType }) {
            dailyRollups[i].sessionsCount += 1
            dailyRollups[i].totalDurationSeconds += row.durationSeconds
            dailyRollups[i].maxDurationSeconds = max(dailyRollups[i].maxDurationSeconds, row.durationSeconds)
        } else {
            dailyRollups.append(DailyUsageRollup(
                date: day, sourceType: row.sourceType, sessionsCount: 1,
                totalDurationSeconds: row.durationSeconds, maxDurationSeconds: row.durationSeconds
            ))
        }
    }

    fileprivate mutating func replace(at index: Int, with row: UsageSession, calendar: Calendar) {
        let old = sessions[index]
        let day = dayKey(old.completedAt, calendar: calendar)
        guard let i = dailyRollups.lastIndex(where: { $0.date == day && $0.sourceType == old.sourceType }),
              let bounds = calendar.dateInterval(of: .day, for: old.completedAt) else { return }
        // A timezone change can put the stored turn on a different local day.
        // Never subtract from a bucket that cannot be reconciled with its details.
        var remaining = UsageStats()
        for (j, other) in sessions.enumerated() where j != index && other.sourceType == old.sourceType
            && other.completedAt >= bounds.start && other.completedAt < bounds.end {
            remaining.add(count: 1, total: other.durationSeconds, longest: other.durationSeconds)
        }
        let bucket = dailyRollups[i]
        guard remaining.turnsCompleted + 1 == bucket.sessionsCount,
              remaining.totalDurationSeconds + old.durationSeconds == bucket.totalDurationSeconds,
              max(remaining.longestDurationSeconds, old.durationSeconds) == bucket.maxDurationSeconds else { return }
        if remaining.turnsCompleted == 0 {
            dailyRollups.remove(at: i)
        } else {
            dailyRollups[i].sessionsCount = remaining.turnsCompleted
            dailyRollups[i].totalDurationSeconds = remaining.totalDurationSeconds
            dailyRollups[i].maxDurationSeconds = remaining.longestDurationSeconds
        }
        sessions[index] = row
        add(row, day: dayKey(row.completedAt, calendar: calendar))
    }
}

/// One writer on the state queue. Settings receives an immutable, copy-on-write snapshot.
final class UsageLedger {
    private let url: URL
    private var stamp: FileStamp?
    private var rejected: FileStamp?
    private var indices: [String: Int] = [:]
    private var currentZone: TimeZone?
    private var nextCompaction = Date.distantPast
    private var dirty = false
    private(set) var store: UsageStore?
    private(set) var revision = 0

    init(url: URL) { self.url = url }

    // Only a genuinely new store can start empty. A decode failure must never reset lifetime totals.
    private func loadIfNeeded(now: Date, calendar: Calendar) throws {
        let current = FileStamp(url.path)
        if let current, current == rejected { throw CocoaError(.fileReadCorruptFile) }
        if store != nil && current == stamp { return }
        var loaded: UsageStore
        do {
            let data = try Data(contentsOf: url)
            do {
                loaded = try JSONDecoder().decode(UsageStore.self, from: data)
            } catch {
                rejected = current
                throw error
            }
        } catch CocoaError.fileReadNoSuchFile where store == nil {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            loaded = UsageStore(trackingStartedAt: now, importStartedAt: nil, sessions: [], dailyRollups: [])
            try JSONEncoder().encode(loaded).write(to: url, options: .withoutOverwriting)
        }
        rejected = current
        var positions: [String: Int] = [:]
        for (index, row) in loaded.sessions.enumerated() {
            guard row.isValid, positions.updateValue(index, forKey: row.key) == nil else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        dirty = try loaded.reconcile(calendar: calendar)
        rejected = nil
        currentZone = calendar.timeZone
        store = loaded
        indices = positions
        stamp = current ?? FileStamp(url.path)
        nextCompaction = .distantPast
        revision += 1
    }

    func record(_ incoming: [UsageSession], now: Date = Date(), zone: TimeZone = .current,
                recovering baseline: UsageStore? = nil) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        try loadIfNeeded(now: now, calendar: calendar)
        guard var next = store, !incoming.isEmpty || dirty || now >= nextCompaction || zone != currentZone else { return }
        let today = calendar.dateInterval(of: .day, for: now)!
        if currentZone != zone {
            if try next.reconcile(calendar: calendar) { dirty = true }
            currentZone = zone
            nextCompaction = .distantPast
        }
        // Midnight can be skipped by DST. Prune only complete days, even when
        // a persisted import boundary falls in the middle of a new local day.
        let boundary = calendar.date(byAdding: .day, value: -60, to: today.start)!
        let cutoff = calendar.startOfDay(for: max(next.detailCutoff ?? .distantPast, boundary))
        let earliest = max(next.earliestImport, cutoff)
        let original = baseline.map { Dictionary(uniqueKeysWithValues: $0.sessions.map { ($0.key, $0) }) }
        for var row in incoming where row.completedAt >= earliest && row.isValid && row.durationSeconds >= 5 {
            let key = row.key
            if let index = indices[key] {
                let old = next.sessions[index]
                if row.completionReason == "final_answer" && old.completionReason != "final_answer" { continue }
                if let original {
                    // A newer live completion wins over a scan that started earlier.
                    // A start-only repair may still improve the duration.
                    if original[key] != old {
                        let start = row.startedAt
                        row = old
                        row.startedAt = start
                    }
                    row.sourceType = old.sourceType
                }
                row.startedAt = min(row.startedAt, old.startedAt)
                guard old != row else { continue }
                next.replace(at: index, with: row, calendar: calendar)
                guard next.sessions[index] != old else { continue }
            } else {
                if original?[key] != nil { continue }
                indices[key] = next.sessions.count
                next.sessions.append(row)
                next.add(row, day: dayKey(row.completedAt, calendar: calendar))
            }
            dirty = true
        }

        if now >= nextCompaction {
            nextCompaction = today.end
            if next.sessions.contains(where: { $0.completedAt < cutoff }) {
                next.detailCutoff = max(next.detailCutoff ?? .distantPast, cutoff)
                next.sessions.removeAll { $0.completedAt < cutoff }
                indices.removeAll(keepingCapacity: true)
                for (index, row) in next.sessions.enumerated() { indices[row.key] = index }
                dirty = true
            }
        }
        guard dirty else { return }
        next.dailyRollups.sort { ($0.date, $0.sourceType) < ($1.date, $1.sourceType) }
        store = next
        let data = try JSONEncoder().encode(next)
        guard stamp != nil, FileStamp(url.path) == stamp else { throw CocoaError(.fileWriteFileExists) }
        try data.write(to: url, options: .atomic)
        stamp = FileStamp(url.path)
        dirty = false
        revision += 1
    }
}

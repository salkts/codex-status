import Foundation

struct RolloutMetadata: Decodable {
    let id: String
    let cwd: String?
    let thread_source: String?
    let thread_name: String?
    let agent_nickname: String?
}

struct RolloutTurn {
    let id: String
    var startedAt: Date?
    var completedAt: Date?
    var reason: String?
    var hasStart = false
    var isProvisional = false

    func usage(threadId: String, source: String?) -> UsageSession? {
        guard let startedAt, let completedAt, let reason else { return nil }
        return UsageSession(threadId: threadId, turnId: id, sourceType: source == "subagent" ? "subagent" : "main",
                            startedAt: startedAt, completedAt: completedAt, completionReason: isProvisional ? "final_answer" : reason)
    }
}

private enum TurnEvent {
    case start(String, Date)
    case context(String, Date)
    case end(String?, Date?, Date?, String, provisional: Bool = false)
}

private final class EventDecoder {
    private let fractional = ISO8601DateFormatter()
    private let seconds = ISO8601DateFormatter()

    init() { fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds] }

    private func date(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        return fractional.date(from: raw) ?? seconds.date(from: raw)
    }

    private func epoch(_ seconds: Double?) -> Date? {
        guard let seconds else { return nil }
        let value = Date(timeIntervalSince1970: seconds)
        return (.distantPast ... .distantFuture).contains(value) ? value : nil
    }

    private struct Envelope: Decodable {
        struct Payload: Decodable {
            struct Metadata: Decodable { let turn_id: String? }
            let type: String?
            let turn_id: String?
            let started_at: Double?
            let completed_at: Double?
            let role: String?
            let phase: String?
            let metadata: Metadata?
            let internal_chat_message_metadata_passthrough: Metadata?
        }
        let type: String
        let timestamp: String?
        let payload: Payload
    }

    private let decoder = JSONDecoder()

    func event(_ line: UnsafeRawBufferPointer, current: RolloutTurn?) -> TurnEvent? {
        // Skip known high-volume non-events before decoding. An unfamiliar field
        // order still goes through the typed decoder, including nested turn IDs.
        let prefix = UnsafeRawBufferPointer(rebasing: line.prefix(160))
        if prefix.containsToken(#""type":"compacted","payload":"#)
            || prefix.containsToken(#""type":"event_msg","payload":{"type":"item_completed""#)
            || prefix.containsToken(#""type":"event_msg","payload":{"type":"token_count""#)
            || prefix.containsToken(#""type":"token_usage_record","payload":"#)
            || prefix.containsToken(#""type":"world_state","payload":"#) { return nil }

        guard let base = line.baseAddress else { return nil }
        let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: line.count, deallocator: .none)
        guard let object = try? decoder.decode(Envelope.self, from: data) else { return nil }
        let payload = object.payload
        switch object.type {
        case "turn_context":
            guard let id = payload.turn_id, id != current?.id, let at = date(object.timestamp) else { return nil }
            return .context(id, at)
        case "event_msg":
            guard let type = payload.type else { return nil }
            let start = epoch(payload.started_at)
            if type == "task_started", let id = payload.turn_id, let at = date(object.timestamp) ?? start {
                return .start(id, at)
            }
            if type == "task_complete", let id = payload.turn_id {
                let end = epoch(payload.completed_at) ?? date(object.timestamp)
                return .end(id, end, start, "completed")
            }
            let lower = type.lowercased()
            if ["abort", "cancel", "interrupt", "stop"].contains(where: lower.contains) {
                return .end(payload.turn_id, date(object.timestamp), start, "stopped")
            }
        case "response_item":
            guard let id = payload.metadata?.turn_id ?? payload.internal_chat_message_metadata_passthrough?.turn_id
            else { return nil }
            if payload.type == "message", payload.role == "assistant", payload.phase == "final_answer" {
                return .end(id, date(object.timestamp), nil, "completed", provisional: true)
            }
            if id != current?.id, let at = date(object.timestamp) { return .context(id, at) }
        default: break
        }
        return nil
    }
}

/// A turn can have several context records, including after compaction. Only events
/// for the same turn may extend its start. A delayed end cannot close its successor.
private struct Timeline {
    var latest: RolloutTurn?
    private var previous: RolloutTurn?

    // A repeated task_started after compaction can be in the tail by itself.
    var coversLatestStart: Bool { previous != nil && latest?.hasStart == true }

    mutating func consume(_ event: TurnEvent) -> RolloutTurn? {
        switch event {
        case let .start(id, at), let .context(id, at):
            if id != latest?.id {
                if id == previous?.id, case .context = event { return nil }
                previous = latest
                latest = RolloutTurn(id: id)
            }
            if case .start = event {
                if latest?.hasStart == true, let first = latest?.startedAt {
                    latest?.startedAt = min(first, at)
                } else {
                    latest?.startedAt = at
                    latest?.hasStart = true
                }
            } else if latest?.startedAt == nil {
                latest?.startedAt = at
            }
            return nil
        case let .end(id, at, start, reason, provisional):
            guard let id = id ?? latest?.id else { return nil }
            var turn: RolloutTurn
            if let latest, latest.id == id {
                turn = latest
            } else if let previous, previous.id == id {
                turn = previous
            } else {
                turn = RolloutTurn(id: id)
            }
            if provisional && turn.reason != nil { return nil }
            turn.isProvisional = provisional
            if !turn.hasStart, let start { turn.startedAt = start }
            turn.completedAt = at ?? turn.completedAt
            turn.reason = reason
            if latest == nil || latest?.id == id || (latest?.reason != nil && previous?.id != id) {
                latest = turn
            } else if previous?.id == id {
                previous = turn
            }
            return turn
        }
    }
}

/// Confined to one queue. Each live log has a small cursor and the two most recent
/// turn states. Neither messages nor file contents are retained across polls.
final class RolloutReader {
    private struct Cursor {
        var stamp: FileStamp
        var offset: Int64 = 0
        var timeline = Timeline()
        var metadata: RolloutMetadata?
        var anchor = Data()
    }

    private var cursors: [String: Cursor] = [:]
    private let decoder = EventDecoder()

    func prune(keeping paths: Set<String>) {
        if cursors.count > paths.count || !cursors.keys.allSatisfy(paths.contains) {
            cursors = cursors.filter { paths.contains($0.key) }
        }
    }

    struct Result {
        let metadata: RolloutMetadata?
        let turn: RolloutTurn?
        let modifiedAt: Date
        let finished: [RolloutTurn]
    }

    func read(_ url: URL, stamp: FileStamp? = nil, needsMetadata: Bool = true) -> Result? {
        let path = url.path
        guard let stamp = stamp ?? FileStamp(path) else {
            cursors.removeValue(forKey: path)
            return nil
        }
        let old = cursors[path]
        var cursor = old ?? Cursor(stamp: stamp)
        do {
            if old?.stamp == stamp {
                if needsMetadata && cursor.metadata == nil {
                    cursor.metadata = try metadata(at: url, size: stamp.size)
                    cursors[path] = cursor
                }
                return Result(metadata: cursor.metadata, turn: cursor.timeline.latest, modifiedAt: stamp.modifiedAt, finished: [])
            }
            let append = stamp.isGrowth(of: cursor.stamp) && matchesAnchor(cursor, at: url)
            if !append { cursor = Cursor(stamp: stamp) }
            if needsMetadata && cursor.metadata == nil {
                cursor.metadata = try metadata(at: url, size: stamp.size)
            }
            var finished: [RolloutTurn] = []
            if append {
                // During a multi-write record, search only the new bytes for an end.
                // Re-read the full line once it can actually be decoded.
                if cursor.offset < cursor.stamp.size, try !JSONLines.hasBoundary(url, from: cursor.stamp.size, to: stamp.size) {
                    cursor.stamp = stamp
                    cursors[path] = cursor
                    return Result(metadata: cursor.metadata, turn: cursor.timeline.latest, modifiedAt: stamp.modifiedAt, finished: [])
                }
                cursor.offset = try JSONLines.read(url, from: cursor.offset, to: stamp.size) { line in
                    if let event = decoder.event(line, current: cursor.timeline.latest),
                       let turn = cursor.timeline.consume(event) {
                        finished.append(turn)
                    }
                    return false
                }
            } else {
                cursor.offset = try readLatest(url, size: stamp.size, into: &cursor.timeline)
            }
            cursor.stamp = stamp
            cursor.anchor = try anchor(at: url, end: cursor.offset)
            cursors[path] = cursor
            return Result(metadata: cursor.metadata, turn: cursor.timeline.latest, modifiedAt: stamp.modifiedAt, finished: finished)
        } catch {
            return nil
        }
    }

    // A file may be truncated and repopulated between polls without changing its inode.
    private func anchor(at url: URL, end: Int64) throws -> Data {
        guard end > 0 else { return Data() }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let count = min(end, 64)
        try handle.seek(toOffset: UInt64(end - count))
        return try handle.read(upToCount: Int(count)) ?? Data()
    }

    private func matchesAnchor(_ cursor: Cursor, at url: URL) -> Bool {
        (try? anchor(at: url, end: cursor.offset)) == cursor.anchor
    }

    private func metadata(at url: URL, size: Int64) throws -> RolloutMetadata? {
        struct Header: Decodable { let type: String; let payload: RolloutMetadata }
        var meta: RolloutMetadata?
        try JSONLines.read(url, to: size) { line in
            if let header = try? JSONDecoder().decode(Header.self, from: Data(line)), header.type == "session_meta" {
                meta = header.payload
            }
            return true
        }
        return meta
    }

    private func readLatest(_ url: URL, size: Int64, into timeline: inout Timeline) throws -> Int64 {
        // A long turn or compaction can move the start outside the tail. Expand
        // geometrically so even a multi-megabyte line is scanned a bounded number of times.
        var span = Int64(JSONLines.chunkSize)
        while true {
            let start = max(0, size - span)
            timeline = Timeline()
            let committed = try JSONLines.read(url, from: start, to: size, skippingFirstFragment: start > 0) { line in
                if let event = decoder.event(line, current: timeline.latest) { _ = timeline.consume(event) }
                return false
            }
            if start == 0 || timeline.coversLatestStart { return committed }
            span *= 4
        }
    }

    /// Runs on a separate utility queue using a separate reader. Read only turn metadata.
    func completed(at url: URL, size: Int64, since cutoff: Date,
                   repairing: [String: UsageSession] = [:]) throws -> [UsageSession] {
        guard let meta = try metadata(at: url, size: size) else { return [] }
        var timeline = Timeline()
        var rows: [String: UsageSession] = [:]
        try JSONLines.read(url, to: size) { line in
            guard let event = decoder.event(line, current: timeline.latest) else { return false }
            if case let .start(id, at) = event, var old = repairing[id],
               at < old.startedAt, old.threadId == meta.id, rows[id] == nil {
                old.startedAt = at
                rows[id] = old
            }
            guard let turn = timeline.consume(event),
                  let row = turn.usage(threadId: meta.id, source: meta.thread_source),
                  row.completedAt >= cutoff else { return false }
            rows[turn.id] = row
            return false
        }
        return Array(rows.values)
    }
}

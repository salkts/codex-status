import Foundation

func testRolloutReader() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: root) }
    let url = root.appendingPathComponent("rollout.jsonl")
    let reader = RolloutReader()
    let iso = ISO8601DateFormatter()
    func time(_ seconds: TimeInterval) -> Date { Date(timeIntervalSinceReferenceDate: seconds) }
    func line(_ seconds: TimeInterval, _ type: String, _ payload: [String: Any]) throws -> Data {
        let stamp = iso.string(from: time(seconds))
        var data = Data(#"{"timestamp":"\#(stamp)","type":"\#(type)","payload":"#.utf8)
        data += try JSONSerialization.data(withJSONObject: payload, options: .sortedKeys)
        data.append(contentsOf: "}\n".utf8)
        return data
    }
    func start(_ id: String, _ seconds: TimeInterval) throws -> Data {
        try line(seconds, "event_msg", ["type": "task_started", "turn_id": id])
    }
    struct FailedCheck: Error { let line: UInt; let detail: String }
    func check(_ ok: Bool, _ detail: String = "", line: UInt = #line) throws {
        if !ok { throw FailedCheck(line: line, detail: detail) }
    }
    func poll(_ bytes: Data = Data(), line: UInt = #line) throws -> RolloutReader.Result {
        if !bytes.isEmpty {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: bytes)
        }
        guard let result = reader.read(url) else { throw FailedCheck(line: line, detail: "read returned nil") }
        return result
    }
    func history(size: Int64? = nil, since: Date = .distantPast) throws -> [UsageSession] {
        try RolloutReader().completed(at: url, size: size ?? FileStamp(url.path)!.size, since: since)
            .sorted { $0.completedAt < $1.completedAt }
    }

    func session(_ name: String) throws -> Data {
        try line(0, "session_meta", ["id": "thread", "cwd": "/fixture", "thread_source": "subagent",
                                     "thread_name": name, "agent_nickname": "R"])
    }
    let header = try session("Review")
    try (header + start("a", 1)).write(to: url)
    try check(reader.read(url, needsMetadata: false)?.turn?.id == "a")
    let initial = try poll()
    let meta = initial.metadata
    try check(meta?.id == "thread" && meta?.cwd == "/fixture" && meta?.thread_source == "subagent")
    try check(meta?.thread_name == "Review" && meta?.agent_nickname == "R")
    try check(initial.turn?.startedAt == time(1) && initial.finished.isEmpty)

    // Marker text is not an event, even with a real timestamp and nested turn fields.
    let fake = #"{"type":"event_msg","payload":{"type":"task_complete","turn_id":"a"}}"#
    let noise = try line(2, "event_msg", ["type": "user_message", "message": fake, "turn_id": "a"]) +
        line(3, "response_item", ["type": "function_call_output", "output": fake + " task_started turn_aborted final_answer",
                                  "nested": ["phase": "final_answer", "turn_id": "other"]])
    let unchanged = try poll(noise)
    try check(unchanged.turn?.id == "a" && unchanged.turn?.completedAt == nil && unchanged.finished.isEmpty)

    let tool = try line(4, "response_item", ["type": "function_call_output",
                                             "output": String(repeating: "x", count: 3 * 1024 * 1024) + fake])
    let compacted = try poll(tool + line(5, "compacted", [:]) +
        line(6, "event_msg", ["type": "context_compacted"]) + line(7, "turn_context", ["turn_id": "a"]))
    for result in [compacted, RolloutReader().read(url)] {
        try check(result?.turn?.id == "a" && result?.turn?.startedAt == time(1))
        try check(result?.turn?.completedAt == nil && result?.finished.isEmpty == true)
    }

    let answer = try line(10, "response_item", ["type": "message", "role": "assistant", "phase": "final_answer",
                                                "metadata": ["turn_id": "a"], "content": ["\u{20ac}"]])
    let split = answer.range(of: Data("\u{20ac}".utf8))!.lowerBound + 1
    let partial = try poll(answer.prefix(split))
    let partialSize = FileStamp(url.path)!.size
    try check(partial.turn?.id == "a" && partial.turn?.completedAt == nil && partial.finished.isEmpty)
    let final = try poll(answer.dropFirst(split))
    try check(final.turn?.completedAt == time(10) && final.finished.count == 1)
    try check(history(size: partialSize).isEmpty)
    let provisional = try history()
    try check(provisional.count == 1 && provisional.first?.durationSeconds == 9)
    try check(poll().finished.isEmpty)

    let explicit = try poll(line(15, "event_msg", ["type": "task_complete", "turn_id": "a",
                                                  "completed_at": time(13).timeIntervalSince1970]))
    try check(explicit.turn?.completedAt == time(13) && explicit.turn?.startedAt == time(1))
    // Neither a late context nor a delayed stop for b should affect c.
    let delayed = try poll(start("b", 16) + start("c", 19) + line(20, "turn_context", ["turn_id": "b"]) +
        line(24, "event_msg", ["type": "turn_aborted", "turn_id": "b"]))
    try check(delayed.turn?.id == "c" && delayed.turn?.startedAt == time(19) && delayed.turn?.completedAt == nil)
    let stopped = try poll(line(30, "event_msg", ["type": "turn_interrupted"]))
    try check(stopped.turn?.id == "c" && stopped.turn?.reason == "stopped")
    try check(poll().finished.isEmpty)

    func usage(_ turn: RolloutTurn) -> UsageSession? {
        turn.usage(threadId: "thread", source: meta?.thread_source)
    }
    let live = (explicit.finished + delayed.finished + stopped.finished).compactMap(usage)
    let scanned = try history()
    try check(final.finished.compactMap(usage) == provisional && live == scanned)
    try check(live.map(\.turnId) == ["a", "b", "c"] && live.map(\.durationSeconds) == [12, 8, 11])
    try check(live.map(\.completionReason) == ["completed", "stopped", "stopped"])
    try check(live.allSatisfy { $0.threadId == "thread" && $0.sourceType == "subagent" })
    try check(history(since: time(24)) == Array(live.suffix(2)))

    // A final answer, its correction, and overlapping scans must only count once.
    let ledger = UsageLedger(url: root.appendingPathComponent("usage.json"))
    let zone = TimeZone(secondsFromGMT: 0)!
    try ledger.record([], now: time(0), zone: zone)
    try ledger.record(provisional + live, now: time(31), zone: zone)
    try ledger.record(scanned + provisional, now: time(31), zone: zone, recovering: ledger.store)
    try check(ledger.store?.sessions == live)
    let stats = ledger.store?.stats(window: .all, source: .subagent, now: time(31), zone: zone)
    try check(stats?.turnsCompleted == 3 && stats?.totalDurationSeconds == 31 && stats?.longestDurationSeconds == 12)

    func rewrite(_ bytes: Data) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: bytes)
    }
    // Shrink in place, then replace the same thread and turn with identical size and mtime.
    let original = FileStamp(url.path)!
    try rewrite(header + start("c", 32))
    try files.setAttributes([.modificationDate: time(40)], ofItemAtPath: url.path)
    let shorter = FileStamp(url.path)!
    try check(shorter.inode == original.inode && shorter.size < original.size)
    let reset = try poll()
    try check(reset.turn?.startedAt == time(32) && reset.turn?.completedAt == nil && reset.finished.isEmpty)
    try (session("Second") + start("c", 36)).write(to: url, options: .atomic)
    try files.setAttributes([.modificationDate: shorter.modifiedAt], ofItemAtPath: url.path)
    let replacement = FileStamp(url.path)!
    try check(replacement.inode != shorter.inode && replacement.size == shorter.size &&
              replacement.modifiedAt == shorter.modifiedAt)
    let replaced = try poll()
    try check(replaced.metadata?.thread_name == "Second" && replaced.turn?.startedAt == time(36))

    // Truncate and regrow past the old offset between polls. A hint is not a completion.
    try rewrite(header + line(41, "response_item", ["type": "message", "role": "assistant", "phase": "commentary",
                                                    "internal_chat_message_metadata_passthrough": ["turn_id": "hint"]]))
    try check(FileStamp(url.path)!.isGrowth(of: replacement))
    let hint = try poll()
    try check(hint.metadata?.thread_name == "Review" && hint.turn?.id == "hint" && hint.turn?.startedAt == time(41))
    try check(hint.turn?.completedAt == nil && hint.finished.isEmpty && history().isEmpty)
    try check(poll(start("hint", 43)).turn?.startedAt == time(43))

    // Either poll may expose the complete JSON, but its delimiter is not another completion.
    let end = try line(55, "event_msg", ["type": "task_complete", "turn_id": "hint"])
    let beforeLF = try poll(end.dropLast())
    let afterLF = try poll(end.suffix(1))
    let committed = try history()
    try check(afterLF.turn?.completedAt == time(55) && committed.count == 1 && committed.first?.durationSeconds == 12)
    let emitted = (beforeLF.finished + afterLF.finished).compactMap(usage)
    try ledger.record(emitted, now: time(56), zone: zone)
    try check(ledger.store?.sessions == live + committed)
    let totals = ledger.store?.stats(window: .all, source: .all, now: time(56), zone: zone)
    try check(totals?.turnsCompleted == 4 && totals?.totalDurationSeconds == 43)
    try check(emitted == committed,
              "Finished before LF: \(beforeLF.finished.count), after LF: \(afterLF.finished.count), history: \(committed.count)")

    // Words in the final message must never hide the enclosing completion.
    let quoted = try poll(start("quoted", 60) + line(70, "event_msg", [
        "type": "task_complete", "turn_id": "quoted", "last_agent_message": "token_count"
    ]))
    try check(quoted.turn?.completedAt == time(70))
    try check(history().last?.turnId == "quoted")

    func beginA() throws {
        try (header + start("A", 1)).write(to: url, options: .atomic)
        try check(poll().turn?.id == "A")
    }
    func responseB(_ seconds: TimeInterval, _ phase: String) throws -> Data {
        try line(seconds, "response_item", ["type": "message", "role": "assistant", "phase": phase,
                                           "internal_chat_message_metadata_passthrough": ["turn_id": "B"]])
    }

    // Commentary establishes B's start even after a completed A and without task_started.
    try beginA()
    let completedA = try poll(line(100, "event_msg", ["type": "task_complete", "turn_id": "A"]))
    let commentary = try poll(responseB(111, "commentary"))
    for result in [commentary, RolloutReader().read(url)] {
        try check(result?.turn?.id == "B" && result?.turn?.startedAt == time(111))
        try check(result?.turn?.completedAt == nil && result?.finished.isEmpty == true)
    }
    try check(history().map(\.turnId) == ["A"])
    let completedB = try poll(responseB(450, "final_answer"))
    for result in [completedB, RolloutReader().read(url)] {
        try check(result?.turn?.id == "B" && result?.turn?.startedAt == time(111))
        try check(result?.turn?.completedAt == time(450) && result?.turn?.reason == "completed")
    }
    let both = try history()
    try check(both.map(\.turnId) == ["A", "B"] && both.map(\.durationSeconds) == [99, 339])
    try check((completedA.finished + completedB.finished).compactMap(usage) == both)

    // A repeated start beyond the 3 MiB tool line must not shorten the cold turn.
    try beginA()
    _ = try poll(tool + start("A", 301) + line(502, "event_msg", ["type": "task_complete", "turn_id": "A"]))
    let repeated = RolloutReader().read(url)?.turn
    try check(repeated?.id == "A" && repeated?.startedAt == time(1) && repeated?.completedAt == time(502))

    let marker = try line(350, "event_msg", ["type": "task_complete", "turn_id": "A",
                                             "last_agent_message": "response_item"])
    let padding = String(repeating: "x", count: 2048)
    let payload = #"{"last_agent_message":"\#(padding)","turn_id":"A","type":"task_complete"}"#
    let reordered = #"{"payload":\#(payload),"timestamp":"\#(iso.string(from: time(350)))","type":"event_msg"}"# + "\n"
    for completion in [marker, Data(reordered.utf8)] {
        try beginA()
        let done = try poll(completion)
        for result in [done, RolloutReader().read(url)] {
            try check(result?.turn?.id == "A" && result?.turn?.completedAt == time(350))
        }
        try check(done.finished.compactMap(usage).map(\.durationSeconds) == [349])
        try check(history() == done.finished.compactMap(usage))
    }

    // An undated abort stops the turn but cannot supply a duration.
    try beginA()
    let abort = #"{"type":"event_msg","payload":{"type":"turn_aborted","turn_id":"A"}}"# + "\n"
    let undated = try poll(Data(abort.utf8))
    for result in [undated, RolloutReader().read(url)] {
        try check(result?.turn?.id == "A" && result?.turn?.startedAt == time(1))
        try check(result?.turn?.reason == "stopped" && result?.turn?.completedAt == nil)
    }
    try check(undated.finished.compactMap(usage).isEmpty && history().isEmpty)

    // The envelope can contain huge strings and arrays before the terminal
    // fields. Split an escaped quote at the chunk edge and use a fake end ID.
    try beginA()
    let prefix = #"{"type":"event_msg","payload":{"last_agent_message":""#
    let pad = String(repeating: "x", count: JSONLines.chunkSize - prefix.utf8.count - 1)
    let firstChunk = Data((prefix + pad + "\\").utf8)
    let interrupted = try poll(firstChunk)
    try check(interrupted.turn?.id == "A" && interrupted.finished.isEmpty)
    let suffix = #"" ] } \"turn_id\":\"fake\"","type":"task_complete","turn_id":"A"},"timestamp":"\#(iso.string(from: time(502)))"}"#
    let big = try poll(Data(suffix.utf8))
    try check(big.finished.compactMap(usage).map(\.durationSeconds) == [501])
    try check(poll(Data("\n".utf8)).finished.isEmpty)
    try check(history() == big.finished.compactMap(usage))

    try beginA()
    let several = try line(510, "response_item", [
        "content": [["text": fake], ["text": pad + pad + " ] \"[\" "]],
        "metadata": ["turn_id": "A"], "type": "message", "role": "assistant", "phase": "final_answer"
    ])
    let bigAnswer = try poll(several)
    try check(bigAnswer.finished.compactMap(usage).map(\.durationSeconds) == [509])
    try check(history() == bigAnswer.finished.compactMap(usage))
    try check(RolloutReader().read(url)?.turn?.completedAt == time(510))

    try beginA()
    let malformed = try poll(line(512, "event_msg", [
        "type": "task_complete", "turn_id": "A", "completed_at": 1.0e100
    ]))
    try check(malformed.turn?.completedAt == time(512))
}

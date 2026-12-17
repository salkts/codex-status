import Foundation

func testRolloutDirectory() throws {
    let fm = FileManager.default
    let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: temp) }

    let root = temp.appendingPathComponent("sessions", isDirectory: true)
    let queue = DispatchQueue(label: "test.rollout-directory")
    let changes = DispatchSemaphore(value: 0)
    let directory = RolloutDirectory(root: root, queue: queue) {
        dispatchPrecondition(condition: .onQueue(queue))
        changes.signal()
    }
    let cutoff = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 3600)
    func files(since date: Date) -> [URL] {
        queue.sync { directory.recentFiles(since: date).map(\.url) }
    }
    func expectChange(_ expected: [URL], line: UInt = #line) {
        let deadline = DispatchTime.now() + 5
        while changes.wait(timeout: deadline) == .success {
            if files(since: cutoff) == expected { return }
        }
        preconditionFailure("Expected \(expected) after events, got \(files(since: cutoff))", line: line)
    }
    func write(_ file: URL, date: Date) throws {
        try Data("1\n".utf8).write(to: file)
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
    }

    precondition(files(since: cutoff).isEmpty)
    let old = root.appendingPathComponent("2022/01/02", isDirectory: true)
    let hidden = old.appendingPathComponent(".hidden", isDirectory: true)
    try fm.createDirectory(at: hidden, withIntermediateDirectories: true)
    let cold = old.appendingPathComponent("cold.jsonl")
    let side = old.appendingPathComponent("side.jsonl")
    try write(cold, date: cutoff.addingTimeInterval(-1))
    try write(side, date: cutoff)
    try write(hidden.appendingPathComponent("child.jsonl"), date: cutoff)
    try write(old.appendingPathComponent(".ignore.jsonl"), date: cutoff)
    try fm.createSymbolicLink(at: old.appendingPathComponent("link.jsonl"), withDestinationURL: side)
    try write(root.appendingPathComponent("state.sqlite-wal"), date: cutoff)
    try fm.createDirectory(at: old.appendingPathComponent("folder.jsonl"), withIntermediateDirectories: true)
    let initial = files(since: cutoff)
    precondition(initial == [side], "Expected \(side), got \(initial)")
    precondition(files(since: cutoff.addingTimeInterval(1)).isEmpty)
    precondition(files(since: cutoff) == [side])

    // The callback cannot run between a write and a read on the same serial queue.
    try queue.sync {
        let handle = try FileHandle(forWritingTo: side)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("2\n".utf8))
        try handle.close()
        let appended = directory.recentFiles(since: cutoff).map(\.url)
        precondition(appended == [side])
        let first = try appended[0].resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        precondition(first.fileSize == 4 && first.contentModificationDate! > cutoff)

        try Data("12345\n".utf8).write(to: side, options: .atomic)
        try fm.setAttributes([.modificationDate: cutoff], ofItemAtPath: side.path)
        let replaced = directory.recentFiles(since: cutoff).map(\.url)
        precondition(replaced == [side])
        let second = try replaced[0].resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        precondition(second.fileSize == 6 && second.contentModificationDate == cutoff)

        // An unrelated cold path should not be statted again until the queue receives its event.
        try write(cold, date: cutoff.addingTimeInterval(10))
        precondition(directory.recentFiles(since: cutoff).map(\.url) == [side])
    }

    expectChange([cold, side])
    try write(hidden.appendingPathComponent("ignored.jsonl"), date: cutoff)
    let added = old.appendingPathComponent("new side.jsonl")
    try write(added, date: cutoff.addingTimeInterval(20))
    expectChange([added, cold, side])
    let renamed = old.appendingPathComponent("renamed.jsonl")
    try fm.moveItem(at: added, to: renamed)
    expectChange([renamed, cold, side])
    try fm.removeItem(at: renamed)
    expectChange([cold, side])

    let incoming = temp.appendingPathComponent("incoming", isDirectory: true)
    try fm.createDirectory(at: incoming, withIntermediateDirectories: true)
    try write(incoming.appendingPathComponent("moved.jsonl"), date: cutoff.addingTimeInterval(30))
    let moved = root.appendingPathComponent("moved", isDirectory: true)
    try fm.moveItem(at: incoming, to: moved)
    expectChange([moved.appendingPathComponent("moved.jsonl"), cold, side])
    try queue.sync {
        try fm.moveItem(at: moved, to: incoming)
        try fm.createSymbolicLink(at: moved, withDestinationURL: incoming)
        precondition(directory.recentFiles(since: cutoff).map(\.url) == [cold, side])
        try fm.removeItem(at: moved)

        var folder = old
        var values = URLResourceValues()
        values.isHidden = true
        try folder.setResourceValues(values)
        precondition(directory.recentFiles(since: cutoff).map(\.url).isEmpty)
    }

    let current = root.appendingPathComponent("moved.jsonl")
    try queue.sync {
        try fm.moveItem(at: root, to: temp.appendingPathComponent("previous"))
        try fm.moveItem(at: incoming, to: root)
        let older = root.appendingPathComponent("before.jsonl")
        try write(older, date: cutoff.addingTimeInterval(-10))
        precondition(directory.recentFiles(since: cutoff).map(\.url) == [current])
        precondition(directory.recentFiles(since: cutoff.addingTimeInterval(-20)).map(\.url) == [current, older])
    }
    let tie = root.appendingPathComponent("also.jsonl")
    try write(tie, date: cutoff.addingTimeInterval(30))
    expectChange([tie, current])
    try fm.removeItem(at: root)
    precondition(files(since: cutoff).isEmpty)
}

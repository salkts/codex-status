import Foundation

struct ChatProcess: Decodable {
    let chatTitle: String?
    let conversationId: String
    let cwd: String?
    let osPid: Int?
    let startedAtMs: Double

    func title(in titles: [String: String]) -> String {
        if let chatTitle, !chatTitle.isEmpty { return chatTitle }
        if let title = titles[conversationId], !title.isEmpty { return title }
        if let cwd, !cwd.isEmpty { return URL(fileURLWithPath: cwd).lastPathComponent }
        return conversationId
    }
}

struct ActiveItem: Equatable {
    let id: String
    let title: String
    let startedAt: Date
    let completedAt: Date?
    var turnKey: String?
}

struct StatusSnapshot {
    enum Kind { case command, completed, running, idle }
    let kind: Kind
    var activeItems: [ActiveItem] = []
    var rolloutCount = 0
    var liveCommands = 0

    var debugSummary: String {
        let names = activeItems.map(\.title).joined(separator: ",")
        switch kind {
        case .command: return "active:\(names) rollouts=\(rolloutCount) liveCommands=\(liveCommands)"
        case .completed: return "completed:\(names) rollouts=\(rolloutCount)"
        case .running: return "running rollouts=\(rolloutCount)"
        case .idle: return "idle"
        }
    }
}

private struct Conversation {
    let id: String
    var title: String?
    var cwd: String?
    let path: String
    let updatedAt: Date
    let turn: RolloutTurn?
    var source: String?

    func isActive(now: Date, hasCommand: Bool) -> Bool {
        guard let turn else { return now.timeIntervalSince(updatedAt) < 600 }
        guard turn.reason == nil, let start = turn.startedAt else { return false }
        return now.timeIntervalSince(start) < 86_400 && (hasCommand || now.timeIntervalSince(updatedAt) < 900)
    }

    func item(start: Date) -> ActiveItem {
        ActiveItem(id: id, title: title ?? URL(fileURLWithPath: cwd ?? path).lastPathComponent,
                   startedAt: start, completedAt: turn?.completedAt, turnKey: turn.map { id + "#" + $0.id })
    }
}

/// File, SQLite, and process metadata are read on the state queue only.
final class ActivitySource {
    private let queue: DispatchQueue
    private let onChange: () -> Void
    private let titlesURL: URL
    private let processesURL: URL
    private let watchedPaths: [String]
    private var watchers: [String: DispatchSourceFileSystemObject] = [:]
    private let defaults: UserDefaults
    private let directory: RolloutDirectory
    private let index: ThreadIndex
    private let reader = RolloutReader()
    private var titles: [String: String] = [:]
    private var titleStamp: FileStamp?
    private var processStamp: FileStamp?
    private var processes: [ChatProcess] = []
    private var activeStarts: [String: TimeInterval]
    private var activeTurns: [String: String]
    private var recent: [RolloutDirectory.File] = []

    init(root: URL, queue: DispatchQueue, defaults: UserDefaults, onChange: @escaping () -> Void) {
        self.queue = queue
        self.onChange = onChange
        self.defaults = defaults
        let state = root.appendingPathComponent("state_5.sqlite").path
        titlesURL = root.appendingPathComponent("session_index.jsonl")
        processesURL = root.appendingPathComponent("process_manager/chat_processes.json")
        watchedPaths = [titlesURL.path, processesURL.path, state, state + "-wal"]
        index = ThreadIndex(path: state)
        directory = RolloutDirectory(root: root.appendingPathComponent("sessions", isDirectory: true),
                                     queue: queue, onChange: onChange)
        activeStarts = defaults.dictionary(forKey: "activeRolloutStartCache") as? [String: TimeInterval] ?? [:]
        activeTurns = defaults.dictionary(forKey: "activeRolloutTurnCache") as? [String: String] ?? [:]
    }

    deinit { watchers.values.forEach { $0.cancel() } }

    // Vnode watches follow the old inode after atomic replacement. Retire them
    // on rename/delete and attach to new or previously missing files on refresh.
    private func watchStateFiles() {
        for path in watchedPaths where watchers[path] == nil {
            let fd = open(path, O_EVTONLY | O_CLOEXEC)
            guard fd >= 0 else { continue }
            let watch = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: [.write, .extend, .rename, .delete, .revoke], queue: queue
            )
            watch.setEventHandler { [weak self] in
                guard let self, let watch = self.watchers[path] else { return }
                if !watch.data.intersection([.rename, .delete, .revoke]).isEmpty {
                    self.watchers.removeValue(forKey: path)?.cancel()
                }
                self.onChange()
            }
            watch.setCancelHandler { close(fd) }
            watchers[path] = watch
            watch.resume()
        }
    }

    private func refreshMetadata() {
        let url = titlesURL
        let stamp = FileStamp(url.path)
        if titleStamp != stamp {
            var next: [String: String] = [:]
            do {
                if let stamp {
                    try JSONLines.read(url, to: stamp.size) { line in
                        if let obj = line.jsonObject(), let id = obj["id"] as? String,
                           let title = obj["thread_name"] as? String, !title.isEmpty {
                            next[id] = title
                        }
                        return false
                    }
                }
                titles = next
                titleStamp = stamp
            } catch { /* Keep the last complete read and retry on the next poll. */ }
        }
        let path = processesURL
        let nextStamp = FileStamp(path.path)
        if processStamp != nextStamp {
            processes = []
            if let data = try? Data(contentsOf: path), let rows = try? JSONDecoder().decode([ChatProcess].self, from: data) {
                processes = rows
                processStamp = nextStamp
            } else {
                processStamp = nil
            }
        }
    }

    func snapshot(now: Date, codexRunning: Bool, dismissed: [String: Date],
                  isAlive: (Int) -> Bool) -> (StatusSnapshot, [UsageSession]) {
        watchStateFiles()
        refreshMetadata()
        let cutoff = now.addingTimeInterval(-86_400)
        recent = directory.recentFiles(since: cutoff)
        var conversations: [String: Conversation] = [:]
        var paths: Set<String> = []
        var completed: [String: UsageSession] = [:]

        func collect(_ url: URL, stamp: FileStamp? = nil, entry: ThreadIndexEntry? = nil) {
            guard paths.insert(url.path).inserted,
                  let result = reader.read(url, stamp: stamp, needsMetadata: entry == nil),
                  let id = entry?.id ?? result.metadata?.id else { return }
            let source = entry?.threadSource ?? result.metadata?.thread_source
            var turn = result.turn
            var updated = result.modifiedAt
            if let archived = entry?.archivedAtMs.map({ Date(timeIntervalSince1970: $0 / 1000) }),
               let start = turn?.startedAt, turn?.reason == nil, archived >= start {
                turn?.completedAt = archived
                turn?.reason = "stopped"
                updated = max(updated, archived)
            }
            let cwd = entry?.cwd ?? result.metadata?.cwd
            let title = titles[id] ?? entry?.title ?? result.metadata?.thread_name ?? result.metadata?.agent_nickname
            var candidate = Conversation(id: id, title: title,
                                         cwd: cwd, path: url.path,
                                         updatedAt: updated, turn: turn, source: source)
            if let existing = conversations[id] {
                // Prefer the indexed name and directory, but time the newest side log.
                var latest = candidate.updatedAt > existing.updatedAt ? candidate : existing
                latest.title = existing.title ?? candidate.title
                latest.cwd = existing.cwd ?? candidate.cwd
                latest.source = latest.source ?? existing.source ?? candidate.source
                candidate = latest
            }
            // One file can receive several turn boundaries between polls.
            for ended in result.finished where ended.id != turn?.id {
                if let row = ended.usage(threadId: id, source: source ?? candidate.source) { completed[row.key] = row }
            }
            if let row = turn?.usage(threadId: id, source: source ?? candidate.source) { completed[row.key] = row }
            conversations[id] = candidate
        }

        for entry in index.recentEntries(since: cutoff) where entry.rolloutPath.hasSuffix(".jsonl") {
            collect(URL(fileURLWithPath: entry.rolloutPath), entry: entry)
        }
        for file in recent { collect(file.url, stamp: file.stamp) }
        reader.prune(keeping: paths)
        let rows = Array(completed.values)

        var commands: [ActiveItem] = []
        for command in processes {
            let start = Date(timeIntervalSince1970: command.startedAtMs / 1000)
            let id = command.conversationId
            guard start > cutoff, start <= .distantFuture, let pid = command.osPid, isAlive(pid) else { continue }
            if let chat = conversations[id], let turn = chat.turn, turn.reason != nil,
               start <= (turn.completedAt ?? chat.updatedAt) { continue }
            commands.append(ActiveItem(id: id, title: command.title(in: titles), startedAt: start, completedAt: nil))
        }

        let commandIds = Set(commands.map(\.id))
        var starts: [String: TimeInterval] = [:]
        var turns: [String: String] = [:]
        var active: [ActiveItem] = []
        var finished: [ActiveItem] = []
        for chat in conversations.values {
            let id = chat.id
            if chat.isActive(now: now, hasCommand: commandIds.contains(id)) {
                var start = chat.turn?.startedAt ?? chat.updatedAt
                if activeTurns[id] == chat.turn?.id, let saved = activeStarts[id] {
                    start = min(start, Date(timeIntervalSince1970: saved))
                }
                starts[id] = start.timeIntervalSince1970
                turns[id] = chat.turn?.id
                active.append(chat.item(start: start))
            } else if chat.source != "subagent", let start = chat.turn?.startedAt, let end = chat.turn?.completedAt,
                      end.timeIntervalSince(start) >= 300, now.timeIntervalSince(end) < 10,
                      let turn = chat.turn, dismissed[id + "#" + turn.id] == nil {
                finished.append(chat.item(start: start))
            }
        }
        if activeStarts != starts {
            activeStarts = starts
            defaults.set(starts, forKey: "activeRolloutStartCache")
        }
        if activeTurns != turns {
            activeTurns = turns
            defaults.set(turns, forKey: "activeRolloutTurnCache")
        }
        active.append(contentsOf: commands.filter { starts[$0.id] == nil })
        if !active.isEmpty {
            active.sort { ($0.startedAt, $0.id) < ($1.startedAt, $1.id) }
            return (StatusSnapshot(kind: .command, activeItems: active, rolloutCount: conversations.count,
                                   liveCommands: commands.count), rows)
        }
        if !finished.isEmpty {
            finished.sort { $0.completedAt! > $1.completedAt! }
            return (StatusSnapshot(kind: .completed, activeItems: finished, rolloutCount: conversations.count), rows)
        }
        return (StatusSnapshot(kind: codexRunning ? .running : .idle, rolloutCount: conversations.count), rows)
    }

    func maintenance(store: UsageStore, now: Date) -> UsageMaintenance {
        UsageMaintenance(recent: recent.map(\.url), store: store, index: index, now: now)
    }
}

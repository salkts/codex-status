import Foundation

/// Prepare on the state queue, then scan a fixed set of file ranges off the live timer queue.
struct UsageMaintenance {
    private struct Job {
        let url: URL
        let size: Int64
        var backfill = false
        var repair: [String: UsageSession] = [:]
    }

    private let cutoff: Date
    private var jobs: [URL: Job] = [:]

    init(recent: [URL], store: UsageStore, index: ThreadIndex, now: Date) {
        // The 24-hour limit selects files. A touched log can contain earlier
        // missed turns that are still within the retained detail window.
        let modifiedSince = now.addingTimeInterval(-86_400)
        cutoff = store.earliestImport
        var remaining: Int64 = 2 * 1024 * 1024 * 1024
        for url in recent.prefix(48) {
            guard let stamp = FileStamp(url.path), stamp.size <= remaining, stamp.modifiedAt >= modifiedSince else { continue }
            remaining -= stamp.size
            jobs[url] = Job(url: url, size: stamp.size, backfill: true)
        }
        let longest = store.sessions.filter { $0.turnId != nil }.sorted {
            ($0.durationSeconds, $0.completedAt) > ($1.durationSeconds, $1.completedAt)
        }
        for session in longest.prefix(16) {
            guard let id = session.turnId, let path = index.rolloutPath(forThreadId: session.threadId),
                  path.hasSuffix(".jsonl"), let stamp = FileStamp(path) else { continue }
            let url = URL(fileURLWithPath: path)
            if jobs[url] == nil {
                guard stamp.size <= remaining else { continue }
                remaining -= stamp.size
                jobs[url] = Job(url: url, size: stamp.size)
            }
            jobs[url]?.repair[id] = session
        }
    }

    func run() -> [UsageSession] {
        let reader = RolloutReader()
        var rows: [UsageSession] = []
        for job in jobs.values {
            autoreleasepool {
                let since = job.backfill ? cutoff : Date.distantFuture
                if let batch = try? reader.completed(at: job.url, size: job.size, since: since,
                                                     repairing: job.repair) {
                    rows.append(contentsOf: batch)
                }
            }
        }
        return rows
    }
}

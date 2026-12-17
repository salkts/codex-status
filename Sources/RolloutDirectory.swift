import CoreServices
import Foundation

/// All reads and event delivery run on the caller's serial queue.
final class RolloutDirectory {
    private let root: URL
    private let queue: DispatchQueue
    private let onChange: () -> Void
    private var rootID: (dev_t, ino_t)?
    private var stream: FSEventStreamRef?
    private var watchPath = ""
    private var indexedSince = Date.distantFuture
    private var nextScan = Date.distantPast
    private var paths = Set<String>()
    private var pendingDirectories = Set<String>()

    init(root: URL, queue: DispatchQueue, onChange: @escaping () -> Void) {
        self.root = root
        self.queue = queue
        self.onChange = onChange
    }

    deinit { stopWatching() }

    typealias File = (url: URL, stamp: FileStamp)

    func recentFiles(since cutoff: Date) -> [File] {
        dispatchPrecondition(condition: .onQueue(queue))
        var info = stat()
        guard stat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            stopWatching()
            rootID = nil
            paths.removeAll()
            pendingDirectories.removeAll()
            return []
        }
        if rootID?.0 != info.st_dev || rootID?.1 != info.st_ino {
            stopWatching()
            rootID = (info.st_dev, info.st_ino)
            nextScan = .distantPast
        }

        // Match the enumerator even if a cached parent is hidden or replaced with a symlink.
        var visible = [root.path: true]
        func isVisible(_ directory: URL) -> Bool {
            let path = directory.path
            if let cached = visible[path] { return cached }
            guard path.hasPrefix(root.path + "/"), isVisible(directory.deletingLastPathComponent()),
                  let values = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isHiddenKey, .isSymbolicLinkKey])
            else { return false }
            let result = values.isDirectory == true && values.isHidden != true && values.isSymbolicLink != true
            visible[path] = result
            return result
        }

        if cutoff < indexedSince || Date() >= nextScan {
            // Subscribe before walking so writes during the walk aren't lost.
            if stream == nil { startWatching() }
            indexedSince = cutoff
            paths.removeAll(keepingCapacity: true)
            scan(root)
            nextScan = Date().addingTimeInterval(stream == nil ? 15 : 300)
        } else if !pendingDirectories.isEmpty {
            // A directory move can also report every descendant. Walk each subtree once.
            var scanned: String?
            for path in pendingDirectories.sorted() {
                if let scanned, path.hasPrefix(scanned) { continue }
                let directory = URL(fileURLWithPath: path, isDirectory: true)
                if isVisible(directory) { scan(directory) }
                scanned = path
            }
        }
        pendingDirectories.removeAll(keepingCapacity: true)

        var recent: [File] = []
        for path in paths {
            let url = URL(fileURLWithPath: path, isDirectory: false)
            guard isVisible(url.deletingLastPathComponent()), let stamp = FileStamp(path, visibleOnly: true),
                  stamp.modifiedAt >= indexedSince else {
                paths.remove(path)
                continue
            }
            if stamp.modifiedAt >= cutoff { recent.append((url, stamp)) }
        }
        return recent.sorted {
            $0.stamp.modifiedAt == $1.stamp.modifiedAt ? $0.url.path < $1.url.path : $0.stamp.modifiedAt > $1.stamp.modifiedAt
        }
    }

    private func scan(_ directory: URL) {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey]
        guard let files = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
        ) else { return }
        for case let url as URL in files where url.pathExtension == "jsonl" {
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true,
                  let date = values.contentModificationDate, date >= indexedSince,
                  let path = localPath(url.path) else { continue }
            paths.insert(path)
        }
    }

    // Preserve the caller's path spelling when macOS resolves /var or /tmp under /private.
    private func localPath(_ path: String) -> String? {
        if !watchPath.isEmpty, path.hasPrefix(watchPath + "/") {
            return root.path + path.dropFirst(watchPath.count)
        }
        return path.hasPrefix(root.path + "/") ? path : nil
    }

    // The stream owns its callback context, but must not keep the directory alive.
    private final class Target {
        weak var directory: RolloutDirectory?
    }

    private func startWatching() {
        guard let canonical = realpath(root.path, nil) else { return }
        defer { free(canonical) }
        watchPath = String(cString: canonical)
        let target = Target()
        target.directory = self
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(target).toOpaque(),
            retain: { pointer in
                _ = Unmanaged<Target>.fromOpaque(pointer!).retain()
                return pointer
            },
            release: { Unmanaged<Target>.fromOpaque($0!).release() },
            copyDescription: nil
        )
        let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot
            | kFSEventStreamCreateFlagNoDefer
        defer { withExtendedLifetime(target) {} }
        guard let stream = FSEventStreamCreate(nil, { stream, pointer, count, rawPaths, flags, _ in
            guard let pointer,
                  let owner = Unmanaged<Target>.fromOpaque(pointer).takeUnretainedValue().directory,
                  owner.stream == stream else { return }
            let names = rawPaths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            var changed = false
            for i in 0..<count {
                if owner.record(String(cString: names[i]), flags: flags[i]) { changed = true }
            }
            if changed { owner.onChange() }
        }, &context, [watchPath] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
        0.15, FSEventStreamCreateFlags(flags)) else { return }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return
        }
        self.stream = stream
    }

    private func stopWatching() {
        guard let stream else { return }
        self.stream = nil
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    private func record(_ path: String, flags: FSEventStreamEventFlags) -> Bool {
        if flags & UInt32(kFSEventStreamEventFlagRootChanged) != 0 {
            rootID = nil
            return true
        }
        let dropped = kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped
            | kFSEventStreamEventFlagEventIdsWrapped
        let mustScan = flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0
        if flags & UInt32(dropped) != 0 {
            nextScan = .distantPast
            return true
        }
        guard let local = localPath(path) else {
            if mustScan { nextScan = .distantPast }
            return mustScan
        }
        guard !local.dropFirst(root.path.count).contains("/.") else { return false }
        if mustScan || flags == 0 || flags & UInt32(kFSEventStreamEventFlagItemIsDir) != 0 {
            pendingDirectories.insert(local.hasSuffix("/") ? local : local + "/")
        } else if local.hasSuffix(".jsonl") {
            paths.insert(local)
        } else {
            return false
        }
        return true
    }
}

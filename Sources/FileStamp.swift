import Foundation

/// File identity is significant: a replacement can have the same size and modification date.
struct FileStamp: Equatable {
    let device: dev_t
    let inode: ino_t
    let size: Int64
    let modifiedAt: Date
    private let changedAt: Date

    init?(_ path: String, visibleOnly: Bool = false) {
        var info = stat()
        let result = visibleOnly ? lstat(path, &info) : stat(path, &info)
        guard result == 0, info.st_mode & S_IFMT == S_IFREG,
              !visibleOnly || info.st_flags & UInt32(UF_HIDDEN) == 0 else { return nil }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modifiedAt = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
        changedAt = Date(timeIntervalSince1970: Double(info.st_ctimespec.tv_sec) + Double(info.st_ctimespec.tv_nsec) / 1e9)
    }

    func isGrowth(of previous: FileStamp) -> Bool {
        device == previous.device && inode == previous.inode && size > previous.size
    }
}

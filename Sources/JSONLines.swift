import Foundation

/// A single, size-bounded pass. The cursor stays on a partial last line so the next
/// append can complete it without keeping a prompt or tool result in memory.
struct JSONLines {
    static let chunkSize = 256 * 1024

    static func hasBoundary(_ url: URL, from start: Int64, to end: Int64) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(start))
        var remaining = end - start
        while remaining > 0 {
            let count = Int(min(remaining, Int64(chunkSize)))
            guard let chunk = try handle.read(upToCount: count), !chunk.isEmpty else {
                throw CocoaError(.fileReadUnknown)
            }
            remaining -= Int64(chunk.count)
            if chunk.withUnsafeBytes({ (bytes: UnsafeRawBufferPointer) in
                memchr(bytes.baseAddress!, 10, bytes.count) != nil
            }) || (remaining == 0 && chunk.last(where: { $0 > 32 }) == 125) { return true }
        }
        return false
    }

    @discardableResult
    static func read(_ url: URL, from start: Int64 = 0, to end: Int64,
                     skippingFirstFragment: Bool = false,
                     visit: (UnsafeRawBufferPointer) -> Bool) throws -> Int64 {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(start))
        var cursor = start
        var committed = start
        var partial = RecordBuffer()
        var skip = skippingFirstFragment
        while cursor < end {
            let done = try autoreleasepool {
                let count = Int(min(end - cursor, Int64(chunkSize)))
                guard let chunk = try handle.read(upToCount: count), !chunk.isEmpty else {
                    throw CocoaError(.fileReadUnknown)
                }
                let stop = chunk.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Bool in
                    let base = bytes.baseAddress!
                    var i = 0
                    while let newline = memchr(base + i, 10, bytes.count - i) {
                        let j = UnsafeRawPointer(newline) - base
                        let line = UnsafeRawBufferPointer(rebasing: bytes[i..<j])
                        committed = cursor + Int64(j + 1)
                        if skip {
                            skip = false
                        } else if !partial.isEmpty {
                            partial.append(line)
                            if partial.withUnsafeBytes(visit) { return true }
                            partial.reset()
                        } else if !line.isEmpty, visit(line) {
                            return true
                        }
                        i = j + 1
                        if i == bytes.count { return false }
                    }
                    if !skip { partial.append(UnsafeRawBufferPointer(rebasing: bytes[i...])) }
                    return false
                }
                if stop { return true }
                cursor += Int64(chunk.count)
                return false
            }
            if done { return committed }
        }
        // A valid record may arrive before its newline. Commit it exactly once.
        if partial.withUnsafeBytes({ $0.last(where: { $0 > 32 }) == 125 && $0.jsonObject() != nil }) {
            _ = partial.withUnsafeBytes(visit)
            return end
        }
        return committed
    }
}

// Only cross-chunk records need storage. For very large records, discard arrays
// and oversized strings while streaming: all fields used by the readers are
// short scalars in objects. JSONDecoder still checks the resulting envelope.
private struct RecordBuffer {
    private var bytes: [UInt8] = []
    private var reducing = false
    private var arrayDepth = 0
    private var stringStart: Int?
    private var dropString = false
    private var escaped = false
    private var invalid = false

    var isEmpty: Bool { !reducing && bytes.isEmpty }

    mutating func reset() {
        bytes.removeAll(keepingCapacity: true)
        reducing = false
        arrayDepth = 0
        stringStart = nil
        dropString = false
        escaped = false
        invalid = false
    }

    func withUnsafeBytes(_ visit: (UnsafeRawBufferPointer) -> Bool) -> Bool {
        guard !invalid, arrayDepth == 0, stringStart == nil else { return false }
        return bytes.withUnsafeBytes(visit)
    }

    mutating func append(_ fragment: UnsafeRawBufferPointer) {
        if !reducing {
            if bytes.count + fragment.count <= JSONLines.chunkSize {
                bytes.append(contentsOf: fragment)
                return
            }
            reducing = true
            let first = bytes
            bytes = []
            first.withUnsafeBytes { reduce($0) }
        }
        reduce(fragment)
    }

    private mutating func reduce(_ fragment: UnsafeRawBufferPointer) {
        guard !invalid, let base = fragment.baseAddress else { return }
        var i = 0
        while i < fragment.count {
            if let start = stringStart {
                // Jump over text and base64 in bulk. A quote is escaped only
                // after an odd run of backslashes, possibly across two reads.
                let quote = memchr(base + i, 34, fragment.count - i)
                let end = quote.map { UnsafeRawPointer($0) - base } ?? fragment.count
                var j = end
                while j > i, fragment[j - 1] == 92 { j -= 1 }
                escaped = ((end - j) % 2 == 1) != (j == i && escaped)
                let closed = quote != nil && !escaped
                let next = end + (quote == nil ? 0 : 1)
                if arrayDepth == 0 {
                    if !dropString && bytes.count - start + next - i > 16 * 1024 {
                        bytes.removeSubrange(start...)
                        dropString = true
                    }
                    if !dropString { bytes.append(contentsOf: fragment[i..<next]) }
                    else if closed { bytes.append(34) }
                }
                if closed { stringStart = nil }
                if quote != nil { escaped = false }
                i = next
                continue
            }
            let byte = fragment[i]
            if byte == 93 && arrayDepth > 0 { arrayDepth -= 1 }
            if arrayDepth == 0 { bytes.append(byte) }
            if byte == 91 { arrayDepth += 1 }
            if byte == 34 {
                stringStart = bytes.count
                dropString = false
            }
            // A malformed record must not keep growing an object indefinitely.
            if bytes.count > JSONLines.chunkSize { invalid = true; return }
            i += 1
        }
    }
}

extension UnsafeRawBufferPointer {
    // Tokens are a cheap rejection filter. Identifiers and timestamps always come from JSON.
    func containsToken(_ token: StaticString) -> Bool {
        memmem(baseAddress, count, token.utf8Start, token.utf8CodeUnitCount) != nil
    }

    func jsonObject() -> [String: Any]? {
        guard let base = baseAddress, !isEmpty else { return nil }
        let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: count, deallocator: .none)
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

import Darwin
import Foundation

/// A bounded JSONL log. Ordinary appends do constant filesystem work; compaction reads only
/// the retained tail in bounded chunks and atomically replaces the original file.
final class StatsLog {
    /// Names of the file that takes the place of a log that gets too long.
    static let tempPrefix = ".stats-", tempSuffix = ".tmp"
    static let maxBytes = Configuration.logging.statsMaxBytes

    enum LogError: Error {
        case invalidEntry
        case entryTooLarge
        case unexpectedEOF
    }

    private let limit: UInt64
    private let retainedBytes: UInt64
    private let chunkSize: Int
    private let lock = NSLock()

    convenience init(config: LoggingConfig) {
        self.init(maxBytes: config.statsMaxBytes, retainedBytes: config.statsRetainedBytes)
    }

    init(maxBytes: Int = StatsLog.maxBytes, retainedBytes: Int? = nil, chunkSize: Int = 64 * 1024) {
        let retained = retainedBytes ?? Configuration.logging.retainedStatsBytes(maxBytes: maxBytes)
        precondition(maxBytes > 0 && retained > 0 && retained <= maxBytes && chunkSize > 0)
        limit = UInt64(maxBytes)
        self.retainedBytes = UInt64(retained)
        self.chunkSize = chunkSize
    }

    /// Accepts one serialized JSON object without a newline. File work is synchronous; callers
    /// should use a background queue. The lock serializes appends and trimming on this instance.
    func append(_ line: String, to url: URL) throws {
        try append([line], to: url)
    }

    /// Several entries in one write. They are stored together or not at all. Returns true if the
    /// log was compacted, which can drop its oldest entries.
    @discardableResult
    func append(_ lines: [String], to url: URL) throws -> Bool {
        guard !lines.isEmpty else { return false }
        var entry = Data()
        for line in lines {
            guard !line.contains("\n"), !line.contains("\r") else { throw LogError.invalidEntry }
            entry.append(contentsOf: line.utf8)
            entry.append(0x0a)
        }
        guard UInt64(entry.count) <= limit else { throw LogError.entryTooLarge }

        lock.lock(); defer { lock.unlock() }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let input = try openFile(url, flags: O_RDWR | O_CREAT | O_APPEND)
        defer { try? input.close() }
        let size = try input.seekToEnd()
        let overLimit = size > limit - UInt64(entry.count)
        var incompleteTail = false
        if size > 0 {
            try input.seek(toOffset: size - 1)
            incompleteTail = try input.read(upToCount: 1)?.first != 0x0a
        }

        if overLimit || incompleteTail {
            // Repair a previously interrupted final write without dropping valid old entries
            // unless the cap also requires it. A new entry larger than the target is kept alone.
            try compact(input, size: size, to: url, appending: entry,
                        target: overLimit ? retainedBytes : limit)
        } else {
            do {
                try writeAll(entry, to: input)
            } catch {
                // A short write followed by an error must not leave a partial JSON record.
                try? input.truncate(atOffset: size)
                throw error
            }
        }
        return overLimit || incompleteTail
    }

    /// Enforce the cap for an existing log at launch, without creating a missing log.
    func trimIfNeeded(at url: URL) throws {
        lock.lock(); defer { lock.unlock() }
        let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { return }
            throw posixError()
        }
        let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? input.close() }
        let size = try input.seekToEnd()
        guard size > limit else { return }
        try compact(input, size: size, to: url, appending: Data(), target: retainedBytes)
    }

    private func compact(_ input: FileHandle, size: UInt64, to url: URL,
                         appending entry: Data, target: UInt64) throws {
        let oldBudget = target > UInt64(entry.count) ? target - UInt64(entry.count) : 0
        let end = oldBudget > 0 ? try completeLineEnd(input, size: size) : 0
        let start = end > oldBudget ? end - oldBudget : 0
        var skipPartialLine = false
        if start > 0, start < end {
            try input.seek(toOffset: start - 1)
            skipPartialLine = try input.read(upToCount: 1)?.first != 0x0a
        }
        try input.seek(toOffset: start)

        let temporary = url.deletingLastPathComponent().appendingPathComponent(Self.tempPrefix + UUID().uuidString + Self.tempSuffix)
        let output = try openFile(temporary, flags: O_WRONLY | O_CREAT | O_EXCL)
        defer {
            try? output.close()
            try? FileManager.default.removeItem(at: temporary)
        }

        var remaining = end - start
        while remaining > 0 {
            // FileHandle's NSData buffers are autoreleased on macOS. Drain each chunk so
            // they cannot accumulate to the full retained size on a long-running queue item.
            try autoreleasepool {
                let count = Int(min(UInt64(chunkSize), remaining))
                guard var chunk = try input.read(upToCount: count), !chunk.isEmpty else { throw LogError.unexpectedEOF }
                remaining -= UInt64(chunk.count)
                if skipPartialLine {
                    guard let newline = chunk.firstIndex(of: 0x0a) else { return }
                    chunk = chunk.subdata(in: (newline + 1)..<chunk.endIndex)
                    skipPartialLine = false
                }
                try writeAll(chunk, to: output)
            }
        }

        try writeAll(entry, to: output)
        try output.synchronize()
        // The temporary file is on the same filesystem: readers see either complete version.
        guard Darwin.rename(temporary.path, url.path) == 0 else { throw posixError() }
    }

    /// Normally one byte suffices. Only an interrupted final write requires a backward scan,
    /// so incomplete bytes do not consume the retention budget for valid older records.
    private func completeLineEnd(_ input: FileHandle, size: UInt64) throws -> UInt64 {
        guard size > 0 else { return 0 }
        try input.seek(toOffset: size - 1)
        if try input.read(upToCount: 1)?.first == 0x0a { return size }
        var end = size
        while end > 0 {
            let count = Int(min(UInt64(chunkSize), end))
            let start = end - UInt64(count)
            try input.seek(toOffset: start)
            let completeEnd: UInt64? = try autoreleasepool {
                var chunk = Data()
                chunk.reserveCapacity(count)
                while chunk.count < count {
                    guard let part = try input.read(upToCount: count - chunk.count), !part.isEmpty else {
                        throw LogError.unexpectedEOF
                    }
                    chunk.append(part)
                }
                if let newline = chunk.lastIndex(of: 0x0a) {
                    return start + UInt64(chunk.distance(from: chunk.startIndex, to: newline) + 1)
                }
                return nil
            }
            if let completeEnd { return completeEnd }
            end = start
        }
        return 0
    }

    private func openFile(_ url: URL, flags: Int32) throws -> FileHandle {
        let descriptor = Darwin.open(url.path, flags | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { throw posixError() }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    private func writeAll(_ data: Data, to file: FileHandle) throws {
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(file.fileDescriptor, base.advanced(by: offset), bytes.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw posixError()
                }
                guard count > 0 else { throw posixError(EIO) }
                offset += count
            }
        }
    }
}

/// The complete lines of a log at one moment. Appends only add bytes behind `size`, and compaction
/// puts a new file in place of this one, so reading needs no lock and never holds up a write.
final class StatsLogReader {
    let size: Int
    private let descriptor: Int32

    /// nil when there is no log yet.
    init?(url: URL) throws {
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw posixError()
        }
        let pos = lseek(fd, 0, SEEK_END)
        guard pos >= 0 else {
            Darwin.close(fd)
            return nil
        }
        descriptor = fd
        size = Int(pos)
    }

    deinit { Darwin.close(descriptor) }

    /// Reads the lines that start at or behind `offset`. A line that does not fit into one chunk
    /// is skipped, and so is a last line without its line feed: its write was interrupted.
    func forEachLine(from offset: Int = 0, chunkSize: Int = 64 * 1024,
                     _ body: (UnsafeRawBufferPointer) throws -> Void) throws {
        try scan(from: offset, chunkSize: chunkSize) { line, _ in
            try body(line)
            return true
        }
    }

    /// Finds an offset to read from without reading the whole log. `isPast` answers whether a line
    /// and all lines above it are of no interest, or nil for a line it cannot read. The result is
    /// often a few lines too early and never too late.
    func offset(chunkSize: Int = 4096, skipping isPast: (UnsafeRawBufferPointer) -> Bool?) throws -> Int {
        var low = 0
        var high = size
        while high - low > chunkSize {
            let middle = low + (high - low) / 2
            var past: Bool?
            var lineEnd = middle
            try scan(from: middle, chunkSize: chunkSize) { line, end in
                past = isPast(line)
                lineEnd = end
                return past == nil && end < high
            }
            if past == true { low = lineEnd } else { high = middle }
        }
        return low
    }

    /// `body` gets a line and the offset behind it, and returns false to stop.
    private func scan(from offset: Int, chunkSize: Int,
                      _ body: (UnsafeRawBufferPointer, Int) throws -> Bool) throws {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: chunkSize, alignment: 1)
        defer { buffer.deallocate() }
        guard let base = buffer.baseAddress else { return }
        // Start one byte early. If that byte ends a line, the line at `offset` is a whole one.
        var position = max(0, offset - 1)
        var skipping = offset > 0
        var filled = 0
        while true {
            let count = try read(into: base + filled, upTo: chunkSize - filled, at: position + filled)
            guard count > 0 else { return }
            filled += count
            var start = 0
            while let newline = memchr(base + start, 0x0a, filled - start) {
                let end = UnsafeRawPointer(newline) - UnsafeRawPointer(base)
                if skipping {
                    skipping = false
                } else {
                    let line = UnsafeRawBufferPointer(start: base + start, count: end - start)
                    guard try body(line, position + end + 1) else { return }
                }
                start = end + 1
            }
            if start == 0, filled == chunkSize {
                skipping = true
                start = filled
            }
            memmove(base, base + start, filled - start)
            position += start
            filled -= start
        }
    }

    private func read(into buffer: UnsafeMutableRawPointer, upTo limit: Int, at offset: Int) throws -> Int {
        let wanted = min(limit, size - offset)
        guard wanted > 0 else { return 0 }
        while true {
            let count = pread(descriptor, buffer, wanted, off_t(offset))
            if count >= 0 { return count }
            guard errno == EINTR else { throw posixError() }
        }
    }
}

private func posixError(_ code: Int32 = errno) -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(code))
}

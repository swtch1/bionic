import Foundation

// MARK: - Writing to files a sync client replaces underneath us.
//
// OneDrive's File Provider swaps a file it is syncing for its own copy at the same path, even while
// bionic holds it open: writes to the old file then fail (ETIMEDOUT) or would land in a file nobody
// sees. The copy holds everything written before the swap, so the fix is to reopen the path.

private struct FileID: Equatable {
    let dev: dev_t
    let ino: ino_t
}

private func fileID(fd: Int32) -> FileID? {
    var st = stat()
    return fstat(fd, &st) == 0 ? FileID(dev: st.st_dev, ino: st.st_ino) : nil
}

private func fileID(path: String) -> FileID? {
    var st = stat()
    return stat(path, &st) == 0 ? FileID(dev: st.st_dev, ino: st.st_ino) : nil
}

/// A file written through positioned writes that keeps writing to its path when the file there is
/// replaced. `perform`'s body must be idempotent - it reruns after a reopen.
final class FollowingFile {
    /// The reopened file is shorter than what was already written: the replacement dropped data.
    struct Shortened: Error, CustomStringConvertible {
        let path: String
        let size: UInt64
        let expected: UInt64
        var description: String {
            "\((path as NSString).lastPathComponent) was replaced by a copy holding \(size) of \(expected) bytes"
        }
    }

    let path: String
    private var handle: FileHandle

    init(path: String, handle: FileHandle) {
        self.path = path
        self.handle = handle
    }

    var fileDescriptor: Int32 { handle.fileDescriptor }

    /// Runs `body` against the file, which must already hold `expectedSize` bytes. Reopens first if
    /// the path names a different file, and reopens and reruns once if `body` throws. Throws
    /// `Shortened` when a reopened file is smaller than `expectedSize`.
    func perform(expectedSize: UInt64, _ body: (FileHandle) throws -> Void) throws {
        if let onDisk = fileID(path: path), onDisk != fileID(fd: handle.fileDescriptor) {
            try reopen(expectedSize: expectedSize, reason: "replaced on disk")
        }
        do {
            try body(handle)
        } catch {
            try reopen(expectedSize: expectedSize, reason: "write failed: \(error.localizedDescription)")
            try body(handle)
        }
    }

    func close() {
        try? handle.close()
    }

    private func reopen(expectedSize: UInt64, reason: String) throws {
        let fresh = try FileHandle(forUpdating: URL(fileURLWithPath: path))
        try? handle.close()
        handle = fresh
        err("bionic: reopened \((path as NSString).lastPathComponent) (\(reason))")
        let size = try fresh.seekToEnd()
        if size < expectedSize { throw Shortened(path: path, size: size, expected: expectedSize) }
    }
}

// MARK: - stdout/stderr. `meeting.sh` points both at listen.log, which sits in the session dir and is
// replaced like any other file there. The paths are captured once, at first use (bionic's first log
// line, before any sync client can act), because what F_GETPATH reports for a replaced file is
// undefined.

/// Re-points stdout and stderr at their original files after those files are replaced.
final class StdioFollower: @unchecked Sendable {
    static let shared = StdioFollower()

    private let lock = NSLock()
    private let tracked: [(fd: Int32, path: String)]

    private init() {
        tracked = [STDOUT_FILENO, STDERR_FILENO].compactMap { fd in
            var st = stat()
            guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
            var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(fd, F_GETPATH, &buf) == 0 else { return nil }
            return (fd, String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
        }
    }

    /// Reattaches any tracked descriptor whose path now names a different file.
    func followIfReplaced() {
        lock.lock(); defer { lock.unlock() }
        for (fd, path) in tracked {
            guard let onDisk = fileID(path: path), onDisk != fileID(fd: fd) else { continue }
            let fresh = open(path, O_WRONLY | O_APPEND)
            guard fresh >= 0 else { continue }
            dup2(fresh, fd)
            Darwin.close(fresh)
        }
    }

    /// Writes to stderr, following a replaced log file. Drops the line if stderr stays unwritable.
    func writeStderr(_ data: Data) {
        followIfReplaced()
        if (try? FileHandle.standardError.write(contentsOf: data)) == nil {
            followIfReplaced()
            try? FileHandle.standardError.write(contentsOf: data)
        }
    }
}

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Atomic file writer using same-directory temporary file + `fsync` + atomic `rename`.
/// Prevents partial writes / corrupted workspace files if iOS Jetsam terminates the app mid-write.
public enum AtomicFileWriter {
    public static func write(
        _ data: Data,
        to destinationURL: URL,
        createIntermediateDirectories: Bool = true
    ) throws {
        let fm = FileManager.default
        let parentURL = destinationURL.deletingLastPathComponent()

        if createIntermediateDirectories {
            do {
                try fm.createDirectory(at: parentURL, withIntermediateDirectories: true)
            } catch {
                throw RuntimeError.ioFailure(
                    operation: "createDirectory",
                    path: parentURL.path,
                    reason: error.localizedDescription
                )
            }
        }

        let tempName = ".miniharness-tmp-\(UUID().uuidString.lowercased())"
        let tempURL = parentURL.appendingPathComponent(tempName, isDirectory: false)
        let tempPath = tempURL.path
        let destPath = destinationURL.path

        let fd = open(tempPath, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
        guard fd >= 0 else {
            throw RuntimeError.ioFailure(
                operation: "open(temp)",
                path: tempPath,
                reason: String(cString: strerror(errno))
            )
        }

        var shouldUnlinkTemp = true
        defer {
            if shouldUnlinkTemp {
                _ = unlink(tempPath)
            }
        }

        do {
            try data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                var remaining = rawBuffer.count
                var offset = 0
                while remaining > 0 {
                    let written = DarwinOrGlibcWrite(fd, base.advanced(by: offset), remaining)
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw RuntimeError.ioFailure(
                            operation: "write",
                            path: tempPath,
                            reason: String(cString: strerror(errno))
                        )
                    }
                    offset += written
                    remaining -= written
                }
            }

            if fsync(fd) != 0 {
                throw RuntimeError.ioFailure(
                    operation: "fsync",
                    path: tempPath,
                    reason: String(cString: strerror(errno))
                )
            }
        } catch {
            _ = close(fd)
            throw error
        }

        if close(fd) != 0 {
            throw RuntimeError.ioFailure(
                operation: "close",
                path: tempPath,
                reason: String(cString: strerror(errno))
            )
        }

        if rename(tempPath, destPath) != 0 {
            throw RuntimeError.ioFailure(
                operation: "rename",
                path: destPath,
                reason: String(cString: strerror(errno))
            )
        }
        shouldUnlinkTemp = false

        // Best-effort parent directory fsync so the directory entry rename is durable.
        let dirFD = open(parentURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if dirFD >= 0 {
            _ = fsync(dirFD)
            _ = close(dirFD)
        }
    }

    private static func DarwinOrGlibcWrite(_ fd: Int32, _ buf: UnsafeRawPointer, _ count: Int) -> Int {
        #if canImport(Darwin)
        return Darwin.write(fd, buf, count)
        #elseif canImport(Glibc)
        return Glibc.write(fd, buf, count)
        #endif
    }
}

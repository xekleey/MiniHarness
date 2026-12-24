import Darwin
import Foundation

/// Pure `openat` + `O_NOFOLLOW` host filesystem containment helpers shared across
/// WebKit-backed local Linux runtimes.
///
/// Guarantees component-by-component directory traversal anchored to an already-open `O_DIRECTORY`
/// host file descriptor so symlink swaps can never escape the mount root.
enum HostPathSecurityPolicy {
    enum TraversalError: Error, Sendable, Equatable {
        case invalidPath(String)
        case escapedRoot
        case posix(operation: String, errnoCode: Int32)
    }

    /// Splits a relative or absolute mount-scoped path into validated path components,
    /// rejecting NUL bytes and any `..` segment that would escape above root.
    static func normalizedComponents(from rawPath: String) throws -> [String] {
        guard !rawPath.utf8.contains(0) else {
            throw TraversalError.invalidPath("Path contains NUL byte.")
        }
        var stack: [String] = []
        for piece in rawPath.split(separator: "/", omittingEmptySubsequences: true) {
            let segment = String(piece)
            if segment == "." {
                continue
            } else if segment == ".." {
                guard !stack.isEmpty else {
                    throw TraversalError.escapedRoot
                }
                stack.removeLast()
            } else {
                stack.append(segment)
            }
        }
        return stack
    }

    /// Walks `components` starting from `anchorDirFD` using `openat(..., O_RDONLY | O_DIRECTORY | O_NOFOLLOW)`,
    /// invokes `body` with the resolved directory FD, and guarantees closing every intermediate FD.
    static func withDirectoryFD<T>(
        anchorDirFD: Int32,
        components: [String],
        _ body: (Int32) throws -> T
    ) throws -> T {
        var currentFD = anchorDirFD
        var openedFDs: [Int32] = []
        defer {
            for fd in openedFDs.reversed() {
                Darwin.close(fd)
            }
        }
        for segment in components {
            let nextFD = segment.withCString {
                Darwin.openat(currentFD, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            }
            guard nextFD >= 0 else {
                throw TraversalError.posix(operation: "openat(dir)", errnoCode: errno)
            }
            openedFDs.append(nextFD)
            currentFD = nextFD
        }
        return try body(currentFD)
    }

    /// Walks all parent segments of `rawPath` from `anchorDirFD` using `O_NOFOLLOW` and invokes `body`
    /// with `(parentDirFD, leafName)`. `leafName` is `nil` when `rawPath` resolves to the anchor itself.
    static func withParentFD<T>(
        anchorDirFD: Int32,
        rawPath: String,
        _ body: (Int32, String?) throws -> T
    ) throws -> T {
        let components = try normalizedComponents(from: rawPath)
        guard let leaf = components.last else {
            return try body(anchorDirFD, nil)
        }
        let parentComponents = Array(components.dropLast())
        return try withDirectoryFD(anchorDirFD: anchorDirFD, components: parentComponents) { parentFD in
            try body(parentFD, leaf)
        }
    }
}

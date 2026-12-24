import Foundation
import MiniRuntimeSPI

// MARK: - fs_read

public struct FSReadTool: AgentTool, Sendable {
    private struct Arguments: Decodable {
        let path: String
        let offsetLine: Int?
        let limitLines: Int?
    }

    public let definition = ToolDefinition(
        name: "fs_read",
        description: "Read a UTF-8 text file or visually inspect an image file (PNG, JPEG, WebP, GIF, HEIC) anywhere in the active runtime filesystem. Records a Read-Before-Edit optimistic lock snapshot.",
        parametersSchema: JSONValue.objectSchema(
            properties: [
                "path": .object([
                    "type": .string("string"),
                    "description": .string("Relative path (from current working directory) or absolute POSIX path (e.g. src/main.py, ~/project/README.md, /etc/hosts)."),
                ]),
                "offsetLine": .object([
                    "type": .string("integer"),
                    "description": .string("Optional 1-based starting line number."),
                    "minimum": .integer(1),
                ]),
                "limitLines": .object([
                    "type": .string("integer"),
                    "description": .string("Optional maximum number of lines to return."),
                    "minimum": .integer(1),
                ]),
            ],
            required: ["path"]
        ),
        concurrencyTrait: .readOnly,
        defaultRiskLevel: .low
    )

    public init() {}

    public func targetPaths(argumentsJSON: String, context: ToolInvocationContext) throws -> [String] {
        let args = try ToolArgumentDecoder.decode(Arguments.self, from: argumentsJSON, toolName: definition.name)
        return [args.path]
    }

    public func execute(argumentsJSON: String, context: ToolInvocationContext) async throws -> ToolOutputPayload {
        let args = try ToolArgumentDecoder.decode(Arguments.self, from: argumentsJSON, toolName: definition.name)
        if let offsetLine = args.offsetLine, offsetLine < 1 {
            throw ModelRecoverableError(
                code: "invalid_arguments",
                message: "offsetLine must be >= 1 (received \(offsetLine)).",
                recoveryHint: "Pass a 1-based line number for offsetLine."
            )
        }
        if let limitLines = args.limitLines, limitLines < 1 {
            throw ModelRecoverableError(
                code: "invalid_arguments",
                message: "limitLines must be >= 1 (received \(limitLines)).",
                recoveryHint: "Pass a positive integer for limitLines."
            )
        }

        let (data, snapshot) = try await context.fileEditGuard.readAndTrack(
            at: args.path,
            in: context.runtimeContext,
            fileSystem: context.fileSystem
        )

        // Visual inspection path for raster images (PNG/JPEG/WebP/GIF/HEIC/BMP/TIFF).
        if AttachmentIngestor.isSupportedImageData(data, filename: snapshot.path) {
            guard data.count <= AttachmentIngestor.maxVisionInputBytes else {
                throw ModelRecoverableError(
                    code: "image_too_large",
                    message: "Image '\(snapshot.path)' (\(AttachmentDescriptor.formatByteCount(Int64(data.count)))) exceeds the \(AttachmentDescriptor.formatByteCount(Int64(AttachmentIngestor.maxVisionInputBytes))) visual inspection limit.",
                    recoveryHint: "Downscale the image with shell utilities before reading it with fs_read."
                )
            }
            let descriptor = AttachmentIngestor.inspect(data: data, path: snapshot.path)
            return ToolOutputPayload(
                text: "Image file: \(snapshot.path) (\(descriptor.promptMetadataSummary))",
                artifactPaths: [snapshot.path],
                attachments: [descriptor]
            )
        }

        if data.contains(0x00) {
            throw ModelRecoverableError(
                code: "binary_file",
                message: "File '\(snapshot.path)' (\(data.count) bytes) appears to be binary (contains NUL bytes) and cannot be read as UTF-8 text.",
                recoveryHint: "Inspect binary files with appropriate metadata or shell utilities instead of fs_read."
            )
        }

        guard let text = String(data: data, encoding: .utf8) else {
            throw ModelRecoverableError(
                code: "invalid_utf8",
                message: "File '\(snapshot.path)' (\(data.count) bytes) is not valid UTF-8 text.",
                recoveryHint: "Inspect file encoding before reading or editing."
            )
        }

        let lines = Self.splitLines(text)
        let totalLines = lines.count
        let startLine = args.offsetLine ?? 1

        if totalLines == 0 {
            return ToolOutputPayload(
                text: "File: \(snapshot.path) (0 lines, 0 bytes)\n<empty file>",
                artifactPaths: [snapshot.path]
            )
        }

        guard startLine <= totalLines else {
            throw ModelRecoverableError(
                code: "line_out_of_range",
                message: "offsetLine \(startLine) exceeds total line count (\(totalLines)) for '\(snapshot.path)'.",
                recoveryHint: "Choose offsetLine between 1 and \(totalLines)."
            )
        }

        let startIdx = startLine - 1
        let endIdx: Int
        if let limit = args.limitLines {
            endIdx = min(totalLines, startIdx + limit)
        } else {
            endIdx = totalLines
        }

        var outputLines: [String] = [
            "File: \(snapshot.path) (lines \(startLine)-\(endIdx) of \(totalLines), \(data.count) bytes)"
        ]
        outputLines.reserveCapacity(endIdx - startIdx + 1)
        for idx in startIdx..<endIdx {
            outputLines.append("\(idx + 1)| \(lines[idx])")
        }

        return ToolOutputPayload(
            text: outputLines.joined(separator: "\n"),
            artifactPaths: [snapshot.path]
        )
    }

    internal static func splitLines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" && text.hasSuffix("\n") {
            lines.removeLast()
        }
        return lines
    }
}

// MARK: - fs_write

public struct FSWriteTool: AgentTool, Sendable {
    private struct Arguments: Decodable {
        let path: String
        let content: String
        let createIntermediateDirectories: Bool?
    }

    public let definition = ToolDefinition(
        name: "fs_write",
        description: "Atomically create a new file or overwrite a previously read file anywhere in the active runtime filesystem, enforcing Read-Before-Edit optimistic locking.",
        parametersSchema: JSONValue.objectSchema(
            properties: [
                "path": .object([
                    "type": .string("string"),
                    "description": .string("Target relative path (from current working directory) or absolute POSIX path."),
                ]),
                "content": .object([
                    "type": .string("string"),
                    "description": .string("Full UTF-8 file contents to write."),
                ]),
                "createIntermediateDirectories": .object([
                    "type": .string("boolean"),
                    "description": .string("Whether to create missing parent directories (default true)."),
                ]),
            ],
            required: ["path", "content"]
        ),
        concurrencyTrait: .workspaceMutating,
        defaultRiskLevel: .medium
    )

    public init() {}

    public func targetPaths(argumentsJSON: String, context: ToolInvocationContext) throws -> [String] {
        let args = try ToolArgumentDecoder.decode(Arguments.self, from: argumentsJSON, toolName: definition.name)
        return [args.path]
    }

    public func execute(argumentsJSON: String, context: ToolInvocationContext) async throws -> ToolOutputPayload {
        let args = try ToolArgumentDecoder.decode(Arguments.self, from: argumentsJSON, toolName: definition.name)
        let data = Data(args.content.utf8)

        let receipt = try await context.fileEditGuard.writeTracked(
            data,
            at: args.path,
            in: context.runtimeContext,
            fileSystem: context.fileSystem,
            lockMode: .createNewOrMatchPriorRead,
            createIntermediateDirectories: args.createIntermediateDirectories ?? true
        )

        let action = receipt.created ? "Created" : "Updated"
        return ToolOutputPayload(
            text: "\(action) \(receipt.path) (\(receipt.byteCount) bytes, sha256: \(receipt.contentSHA256)).",
            artifactPaths: [receipt.path]
        )
    }
}

// MARK: - fs_edit

public struct FSEditTool: AgentTool, Sendable {
    private struct Arguments: Decodable {
        let path: String
        let oldText: String
        let newText: String
        let replaceAll: Bool?
    }

    public let definition = ToolDefinition(
        name: "fs_edit",
        description: "Apply an exact text replacement to a previously read file, strictly enforcing Read-Before-Edit optimistic locking.",
        parametersSchema: JSONValue.objectSchema(
            properties: [
                "path": .object([
                    "type": .string("string"),
                    "description": .string("Target existing file path."),
                ]),
                "oldText": .object([
                    "type": .string("string"),
                    "description": .string("Exact existing substring to replace (must be non-empty)."),
                ]),
                "newText": .object([
                    "type": .string("string"),
                    "description": .string("Replacement text."),
                ]),
                "replaceAll": .object([
                    "type": .string("boolean"),
                    "description": .string("Replace every occurrence if true; otherwise require exactly one unique match (default false)."),
                ]),
            ],
            required: ["path", "oldText", "newText"]
        ),
        concurrencyTrait: .workspaceMutating,
        defaultRiskLevel: .medium
    )

    public init() {}

    public func targetPaths(argumentsJSON: String, context: ToolInvocationContext) throws -> [String] {
        let args = try ToolArgumentDecoder.decode(Arguments.self, from: argumentsJSON, toolName: definition.name)
        return [args.path]
    }

    public func execute(argumentsJSON: String, context: ToolInvocationContext) async throws -> ToolOutputPayload {
        let args = try ToolArgumentDecoder.decode(Arguments.self, from: argumentsJSON, toolName: definition.name)
        guard !args.oldText.isEmpty else {
            throw ModelRecoverableError(
                code: "invalid_arguments",
                message: "oldText must not be empty.",
                recoveryHint: "Specify a non-empty exact substring to replace."
            )
        }
        guard args.oldText != args.newText else {
            throw ModelRecoverableError(
                code: "no_op_edit",
                message: "oldText and newText are identical; no change would be made.",
                recoveryHint: "Provide different newText or skip editing."
            )
        }

        // Verify the Read-Before-Edit optimistic lock BEFORE searching `oldText`, so unread files
        // and externally modified files always report `read_before_edit_required` / `stale_file_conflict`
        // rather than a misleading `edit_target_not_found`.
        let currentData = try await context.fileEditGuard.readVerifiedForEdit(
            at: args.path,
            in: context.runtimeContext,
            fileSystem: context.fileSystem
        )
        guard let currentText = String(data: currentData, encoding: .utf8) else {
            throw ModelRecoverableError(
                code: "invalid_utf8",
                message: "File '\(args.path)' is not valid UTF-8 text and cannot be edited with fs_edit."
            )
        }

        let matchRanges = Self.findAllRanges(of: args.oldText, in: currentText)
        guard !matchRanges.isEmpty else {
            throw ModelRecoverableError(
                code: "edit_target_not_found",
                message: "Target text was not found in '\(args.path)'.",
                recoveryHint: "Call fs_read to inspect the exact file contents and whitespace before retrying fs_edit."
            )
        }

        let replaceAll = args.replaceAll ?? false
        if matchRanges.count > 1 && !replaceAll {
            throw ModelRecoverableError(
                code: "edit_target_ambiguous",
                message: "Target text matched \(matchRanges.count) locations in '\(args.path)' while replaceAll is false.",
                recoveryHint: "Provide more surrounding context in oldText to make the match unique, or set replaceAll=true."
            )
        }

        let updatedText: String
        let replacementsCount: Int
        if replaceAll {
            updatedText = currentText.replacingOccurrences(of: args.oldText, with: args.newText)
            replacementsCount = matchRanges.count
        } else {
            var mutable = currentText
            mutable.replaceSubrange(matchRanges[0], with: args.newText)
            updatedText = mutable
            replacementsCount = 1
        }

        let updatedData = Data(updatedText.utf8)
        let receipt = try await context.fileEditGuard.writeTracked(
            updatedData,
            at: args.path,
            in: context.runtimeContext,
            fileSystem: context.fileSystem,
            lockMode: .requirePriorRead,
            createIntermediateDirectories: false
        )

        return ToolOutputPayload(
            text: "Edited \(receipt.path): replaced \(replacementsCount) occurrence(s) (\(receipt.byteCount) bytes, sha256: \(receipt.contentSHA256)).",
            artifactPaths: [receipt.path]
        )
    }

    private static func findAllRanges(of needle: String, in haystack: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var searchStart = haystack.startIndex
        while searchStart < haystack.endIndex,
              let range = haystack.range(of: needle, range: searchStart..<haystack.endIndex) {
            ranges.append(range)
            searchStart = range.upperBound
        }
        return ranges
    }
}

// MARK: - fs_list

public struct FSListTool: AgentTool, Sendable {
    private struct Arguments: Decodable {
        let path: String?
        let recursive: Bool?
        let maxDepth: Int?
        let maxEntries: Int?
        let includeHidden: Bool?
    }

    public let definition = ToolDefinition(
        name: "fs_list",
        description: "List files and directories anywhere in the active runtime filesystem with metadata.",
        parametersSchema: JSONValue.objectSchema(
            properties: [
                "path": .object([
                    "type": .string("string"),
                    "description": .string("Directory path (defaults to current working directory)."),
                ]),
                "recursive": .object([
                    "type": .string("boolean"),
                    "description": .string("Recurse into subdirectories (default false)."),
                ]),
                "maxDepth": .object([
                    "type": .string("integer"),
                    "description": .string("Maximum recursion depth when recursive=true (1-10, default 3)."),
                    "minimum": .integer(1),
                    "maximum": .integer(10),
                ]),
                "maxEntries": .object([
                    "type": .string("integer"),
                    "description": .string("Maximum entries to return (1-2000, default 200)."),
                    "minimum": .integer(1),
                    "maximum": .integer(2000),
                ]),
                "includeHidden": .object([
                    "type": .string("boolean"),
                    "description": .string("Include dotfiles starting with '.' (default false)."),
                ]),
            ]
        ),
        concurrencyTrait: .readOnly,
        defaultRiskLevel: .low
    )

    public init() {}

    public func execute(argumentsJSON: String, context: ToolInvocationContext) async throws -> ToolOutputPayload {
        let args = try ToolArgumentDecoder.decode(Arguments.self, from: argumentsJSON, toolName: definition.name)
        let rootPath = args.path ?? context.runtimeContext.workingDirectory
        let recursive = args.recursive ?? false
        let maxDepth = args.maxDepth ?? 3
        let maxEntries = args.maxEntries ?? 200
        let includeHidden = args.includeHidden ?? false

        guard (1...10).contains(maxDepth) else {
            throw ModelRecoverableError(code: "invalid_arguments", message: "maxDepth must be between 1 and 10.")
        }
        guard (1...2000).contains(maxEntries) else {
            throw ModelRecoverableError(code: "invalid_arguments", message: "maxEntries must be between 1 and 2000.")
        }

        var lines: [String] = []
        var truncated = false

        func walk(dirPath: String, depth: Int) async throws {
            let entries = try await context.fileSystem.listDirectory(at: dirPath)
            for entry in entries {
                if !includeHidden && entry.name.hasPrefix(".") {
                    continue
                }
                if lines.count >= maxEntries {
                    truncated = true
                    return
                }
                let kindTag: String = switch entry.stat.kind {
                case .directory: "dir"
                case .regularFile: "file"
                case .symbolicLink: "symlink"
                case .other: "other"
                }
                lines.append("[\(kindTag)] \(entry.guestPath) (\(entry.stat.size) B)")
                // Never follow symlinks during recursive walk (prevents symlink loops).
                if recursive && entry.stat.kind == .directory && depth < maxDepth {
                    try await walk(dirPath: entry.guestPath, depth: depth + 1)
                    if truncated { return }
                }
            }
        }

        try await walk(dirPath: rootPath, depth: 1)

        if lines.isEmpty {
            return ToolOutputPayload(text: "Directory '\(rootPath)' is empty.")
        }

        if truncated {
            lines.append("... [truncated at \(maxEntries) entries]")
        }
        return ToolOutputPayload(text: lines.joined(separator: "\n"))
    }
}

// MARK: - fs_grep

public struct FSGrepTool: AgentTool, Sendable {
    private struct Arguments: Decodable {
        let pattern: String
        let path: String?
        let isRegex: Bool?
        let caseSensitive: Bool?
        let maxMatches: Int?
        let maxFileBytes: Int?
    }

    public let definition = ToolDefinition(
        name: "fs_grep",
        description: "Search for literal text or regular expression matches across files in the active runtime filesystem.",
        parametersSchema: JSONValue.objectSchema(
            properties: [
                "pattern": .object([
                    "type": .string("string"),
                    "description": .string("Non-empty search pattern."),
                ]),
                "path": .object([
                    "type": .string("string"),
                    "description": .string("Target file or directory path (defaults to current working directory)."),
                ]),
                "isRegex": .object([
                    "type": .string("boolean"),
                    "description": .string("Interpret pattern as regular expression when true (default false)."),
                ]),
                "caseSensitive": .object([
                    "type": .string("boolean"),
                    "description": .string("Case-sensitive match when true (default true)."),
                ]),
                "maxMatches": .object([
                    "type": .string("integer"),
                    "description": .string("Maximum matching lines to return (1-1000, default 100)."),
                    "minimum": .integer(1),
                    "maximum": .integer(1000),
                ]),
                "maxFileBytes": .object([
                    "type": .string("integer"),
                    "description": .string("Skip regular files larger than this byte cap (default 1048576)."),
                    "minimum": .integer(1),
                    "maximum": .integer(10_485_760),
                ]),
            ],
            required: ["pattern"]
        ),
        concurrencyTrait: .readOnly,
        defaultRiskLevel: .low
    )

    public init() {}

    public func execute(argumentsJSON: String, context: ToolInvocationContext) async throws -> ToolOutputPayload {
        let args = try ToolArgumentDecoder.decode(Arguments.self, from: argumentsJSON, toolName: definition.name)
        guard !args.pattern.isEmpty else {
            throw ModelRecoverableError(code: "invalid_arguments", message: "pattern must not be empty.")
        }

        let targetPath = args.path ?? context.runtimeContext.workingDirectory
        let isRegex = args.isRegex ?? false
        let caseSensitive = args.caseSensitive ?? true
        let maxMatches = args.maxMatches ?? 100
        let maxFileBytes = args.maxFileBytes ?? 1_048_576

        guard (1...1000).contains(maxMatches) else {
            throw ModelRecoverableError(code: "invalid_arguments", message: "maxMatches must be between 1 and 1000.")
        }
        guard (1...10_485_760).contains(maxFileBytes) else {
            throw ModelRecoverableError(code: "invalid_arguments", message: "maxFileBytes must be between 1 and 10485760.")
        }

        // Prefer runtime-native content search (e.g. remote rg/grep over SSH) when supported.
        if context.runtime.descriptor.capabilities.contains(.remoteContentSearch),
           let searchable = context.runtime as? any ContentSearchableRuntime {
            let resolvedRoot = (try? context.fileSystem.canonicalGuestPath(for: targetPath)) ?? targetPath
            let query = ContentSearchQuery(
                pattern: args.pattern,
                rootPath: resolvedRoot,
                isRegex: isRegex,
                caseSensitive: caseSensitive,
                maxMatches: maxMatches,
                maxFileBytes: maxFileBytes
            )
            let searchResult = try await searchable.searchContent(query, in: context.runtimeContext)
            if searchResult.matches.isEmpty {
                let scannedDesc = searchResult.scannedFiles.map { " across \($0) file(s)" } ?? ""
                return ToolOutputPayload(text: "No matches found for '\(args.pattern)'\(scannedDesc).")
            }
            var lines = searchResult.matches.map { "\($0.path):\($0.lineNumber): \($0.lineText)" }
            if searchResult.truncated {
                lines.append("... [truncated at \(maxMatches) matches]")
            }
            return ToolOutputPayload(text: lines.joined(separator: "\n"))
        }

        let regex: NSRegularExpression?
        if isRegex {
            let opts: NSRegularExpression.Options = caseSensitive ? [] : [.caseInsensitive]
            do {
                regex = try NSRegularExpression(pattern: args.pattern, options: opts)
            } catch {
                throw ModelRecoverableError(
                    code: "invalid_regex",
                    message: "Invalid regular expression '\(args.pattern)': \(error.localizedDescription)",
                    recoveryHint: "Fix the regular expression syntax or set isRegex=false for literal search."
                )
            }
        } else {
            regex = nil
        }

        var matches: [String] = []
        var truncated = false
        var scannedFiles = 0

        func searchFile(path: String, size: UInt64) async throws {
            guard size <= UInt64(maxFileBytes) else { return }
            let data = try await context.fileSystem.readFile(at: path)
            guard !data.contains(0x00), let text = String(data: data, encoding: .utf8) else {
                return
            }
            scannedFiles += 1
            let lines = FSReadTool.splitLines(text)
            for (index, line) in lines.enumerated() {
                let matched: Bool
                if let regex {
                    let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
                    matched = regex.firstMatch(in: line, options: [], range: nsRange) != nil
                } else if caseSensitive {
                    matched = line.contains(args.pattern)
                } else {
                    matched = line.range(of: args.pattern, options: .caseInsensitive) != nil
                }

                if matched {
                    matches.append("\(path):\(index + 1): \(line)")
                    if matches.count >= maxMatches {
                        truncated = true
                        return
                    }
                }
            }
        }

        func walkDirectory(dirPath: String, depth: Int) async throws {
            guard depth <= 20 else { return }
            let entries = try await context.fileSystem.listDirectory(at: dirPath)
            for entry in entries {
                if entry.name == ".git" {
                    continue
                }
                if entry.stat.kind == .regularFile {
                    try await searchFile(path: entry.guestPath, size: entry.stat.size)
                    if truncated { return }
                } else if entry.stat.kind == .directory {
                    try await walkDirectory(dirPath: entry.guestPath, depth: depth + 1)
                    if truncated { return }
                }
            }
        }

        let rootStat = try await context.fileSystem.stat(at: targetPath, followLinks: true)
        switch rootStat.kind {
        case .regularFile:
            try await searchFile(path: targetPath, size: rootStat.size)
        case .directory:
            try await walkDirectory(dirPath: targetPath, depth: 1)
        default:
            throw ModelRecoverableError(
                code: "unsupported_file_kind",
                message: "Cannot search '\(targetPath)' of kind '\(rootStat.kind.rawValue)'."
            )
        }

        if matches.isEmpty {
            return ToolOutputPayload(text: "No matches found for '\(args.pattern)' across \(scannedFiles) file(s).")
        }

        if truncated {
            matches.append("... [truncated at \(maxMatches) matches]")
        }
        return ToolOutputPayload(text: matches.joined(separator: "\n"))
    }
}

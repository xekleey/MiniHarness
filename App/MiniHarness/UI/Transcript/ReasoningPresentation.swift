import Foundation

/// Single source of truth for reasoning disclosure display metadata:
/// localized duration label, extracted headline/summary preview, and streaming vs settled wording.
struct ReasoningPresentation: Equatable, Sendable {
    let title: String
    let summary: String?
    let durationText: String?

    static func make(
        text: String,
        durationMilliseconds: Int64?,
        isStreaming: Bool
    ) -> ReasoningPresentation {
        let summary = extractSummary(from: text, preferLatest: isStreaming)
        let durationText = durationMilliseconds.flatMap { $0 > 0 ? formatDuration($0) : nil }

        let title: String
        if isStreaming {
            title = String(localized: "Thinking…")
        } else if let durationText {
            title = String(localized: "Thought for \(durationText)")
        } else {
            title = String(localized: "Thought process")
        }

        return ReasoningPresentation(
            title: title,
            summary: summary,
            durationText: durationText
        )
    }

    static func formatDuration(_ milliseconds: Int64) -> String {
        guard milliseconds >= 1_000 else {
            return "<1s"
        }
        let totalSeconds = max(1, Int((Double(milliseconds) / 1_000.0).rounded()))
        if totalSeconds < 60 {
            return "\(totalSeconds)s"
        }
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        if seconds == 0 {
            return "\(minutes)m"
        }
        return "\(minutes)m \(seconds)s"
    }

    /// Single-pass concise summary extraction from raw thought text.
    /// Prefers real CommonMark ATX headings (`### Heading`) or standalone bold headline lines
    /// (`**Heading**`), avoiding C/Obj-C directives (`#include`) and inline sentence emphasis
    /// (`**Note:** ...`). Otherwise returns the first (or latest while streaming) clean line.
    static func extractSummary(from text: String, preferLatest: Bool) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var chosenHeading: String?
        var chosenLine: String?

        for rawLine in trimmed.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            if let heading = extractATXHeading(from: line) ?? extractStandaloneBoldHeading(from: line) {
                if preferLatest || chosenHeading == nil {
                    chosenHeading = heading
                }
            }

            let cleaned = sanitizeInlineMarkdown(stripLeadingListPrefix(line))
            if !cleaned.isEmpty, (preferLatest || chosenLine == nil) {
                chosenLine = cleaned
            }

            if !preferLatest && chosenHeading != nil {
                break
            }
        }

        guard let chosen = chosenHeading ?? chosenLine else { return nil }
        return truncateSummary(chosen)
    }

    /// Matches CommonMark ATX headings: 1–6 leading `#` followed by space/tab (never `#include`, `#define`, `#pragma`).
    private static func extractATXHeading(from line: String) -> String? {
        var idx = line.startIndex
        var hashCount = 0
        while idx < line.endIndex && line[idx] == "#" {
            hashCount += 1
            if hashCount > 6 { return nil }
            idx = line.index(after: idx)
        }
        guard hashCount >= 1, idx < line.endIndex, line[idx] == " " || line[idx] == "\t" else {
            return nil
        }
        let content = sanitizeInlineMarkdown(String(line[idx...]))
        return content.isEmpty ? nil : content
    }

    /// Matches a standalone bold headline line (`**Title**` or `**Title**:`), ignoring inline emphasis inside prose.
    private static func extractStandaloneBoldHeading(from line: String) -> String? {
        let stripped = stripLeadingListPrefix(line)
        guard stripped.hasPrefix("**") else { return nil }
        let innerStart = stripped.index(stripped.startIndex, offsetBy: 2)
        guard let closeRange = stripped[innerStart...].range(of: "**") else { return nil }
        let trailing = stripped[closeRange.upperBound...].trimmingCharacters(in: .whitespaces)
        guard trailing.isEmpty || trailing == ":" || trailing == "：" else { return nil }
        let inner = sanitizeInlineMarkdown(String(stripped[innerStart..<closeRange.lowerBound]))
        return inner.count >= 2 ? inner : nil
    }

    private static func stripLeadingListPrefix(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespaces)
        while s.hasPrefix(">") {
            s = String(s.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        if s.hasPrefix("- ") || s.hasPrefix("* ") || s.hasPrefix("+ ") {
            return String(s.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        }
        if let firstSpace = s.firstIndex(of: " "), firstSpace != s.startIndex {
            let prefix = s[..<firstSpace]
            if prefix.count <= 4,
               let last = prefix.last,
               last == "." || last == ")",
               prefix.dropLast().allSatisfy(\.isNumber) {
                return String(s[s.index(after: firstSpace)...]).trimmingCharacters(in: .whitespaces)
            }
        }
        return s
    }

    private static func sanitizeInlineMarkdown(_ raw: String) -> String {
        let stripped = raw
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return "" }
        return stripped
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    private static func truncateSummary(_ raw: String, maxCharacters: Int = 120) -> String {
        guard raw.count > maxCharacters else { return raw }
        return String(raw.prefix(maxCharacters - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }
}

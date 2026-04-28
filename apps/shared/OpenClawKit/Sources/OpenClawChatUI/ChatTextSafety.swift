import Foundation

enum ChatTextSafety {
    private static let maxRenderedCharacters = 8_000
    private static let maxRenderedLines = 120
    private static let maxStreamingCharacters = 4_000
    private static let maxStreamingLines = 80
    private static let truncationNotice = "\n\n[truncated on iOS]"

    static func sanitizeInboundMessage(_ message: OpenClawChatMessage) -> OpenClawChatMessage {
        let normalizedRole = message.role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let sanitizedContent = message.content.map { content in
            let sanitizedText = self.sanitizeInboundText(content.text, role: normalizedRole)
            let sanitizedThinking = self.clampForDisplay(
                content.thinking,
                maxCharacters: self.maxRenderedCharacters,
                maxLines: self.maxRenderedLines)

            return OpenClawChatMessageContent(
                type: content.type,
                text: sanitizedText,
                thinking: sanitizedThinking,
                thinkingSignature: content.thinkingSignature,
                mimeType: content.mimeType,
                fileName: content.fileName,
                content: content.content,
                id: content.id,
                name: content.name,
                arguments: content.arguments)
        }

        return OpenClawChatMessage(
            id: message.id,
            role: message.role,
            content: sanitizedContent,
            timestamp: message.timestamp,
            toolCallId: message.toolCallId,
            toolName: message.toolName,
            usage: message.usage,
            stopReason: message.stopReason)
    }

    static func sanitizeStreamingText(_ text: String) -> String {
        self.clampForDisplay(
            self.normalizeNewlines(text),
            maxCharacters: self.maxStreamingCharacters,
            maxLines: self.maxStreamingLines) ?? ""
    }

    static func sanitizeErrorText(_ text: String) -> String {
        self.clampForDisplay(
            self.normalizeNewlines(text),
            maxCharacters: self.maxStreamingCharacters,
            maxLines: self.maxStreamingLines) ?? ""
    }

    static func shouldBypassMarkdown(for text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let normalized = self.normalizeNewlines(trimmed)
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if normalized.count >= self.maxRenderedCharacters || lines.count >= self.maxRenderedLines {
            return true
        }

        let stackFrameCount = lines.reduce(into: 0) { count, line in
            if self.looksLikeStackFrame(line) {
                count += 1
            }
        }
        if stackFrameCount >= 2 {
            return true
        }

        let structuredLogLineCount = lines.reduce(into: 0) { count, line in
            if self.looksLikeStructuredLogLine(line) {
                count += 1
            }
        }
        return structuredLogLineCount >= 3
    }

    private static func sanitizeInboundText(_ text: String?, role: String) -> String? {
        guard let text else { return nil }

        let normalized: String
        if role == "user" {
            normalized = ChatMarkdownPreprocessor.preprocess(markdown: text).cleaned
        } else {
            normalized = self.normalizeNewlines(text).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return self.clampForDisplay(
            normalized,
            maxCharacters: self.maxRenderedCharacters,
            maxLines: self.maxRenderedLines)
    }

    private static func clampForDisplay(_ text: String?, maxCharacters: Int, maxLines: Int) -> String? {
        guard let text else { return nil }
        let normalized = self.normalizeNewlines(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }

        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var truncated = false

        if lines.count > maxLines {
            lines = Array(lines.prefix(maxLines))
            truncated = true
        }

        var output = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if output.count > maxCharacters {
            let index = output.index(output.startIndex, offsetBy: maxCharacters)
            output = String(output[..<index]).trimmingCharacters(in: .whitespacesAndNewlines)
            truncated = true
        }

        guard !output.isEmpty else { return nil }
        if truncated {
            output.append(self.truncationNotice)
        }
        return output
    }

    private static func normalizeNewlines(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private static func looksLikeStackFrame(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.hasPrefix("at ") || trimmed.hasPrefix("at async ") {
            return true
        }
        if trimmed.contains("file:///") && (trimmed.contains(":") || trimmed.contains("(")) {
            return true
        }
        return trimmed.range(
            of: #"^[A-Za-z0-9_.$<>-]+\s*\(.*:\d+:\d+\)$"#,
            options: .regularExpression) != nil
    }

    private static func looksLikeStructuredLogLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.range(
            of: #"^(?:System|Assistant|Internal|Hook System)(?:\s+\([^)]*\))?:\s*\[(?:[A-Za-z]{3}\s+)?\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}"#,
            options: [.regularExpression, .caseInsensitive]) != nil
        {
            return true
        }
        if trimmed.range(
            of: #"^(?:Error|Exception|Traceback|Stack trace|Caused by)\b"#,
            options: [.regularExpression, .caseInsensitive]) != nil
        {
            return true
        }
        if trimmed.range(
            of: #"\b(?:file://|SIG[A-Z]+|errno\b|exit code\b|signal\b|stack trace\b)"#,
            options: [.regularExpression, .caseInsensitive]) != nil
        {
            return true
        }
        return false
    }
}

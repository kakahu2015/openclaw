import Foundation

@MainActor
public final class TalkHiddenMessageRegistry {
    public static let shared = TalkHiddenMessageRegistry()

    private struct Entry {
        let sessionKey: String
        let text: String
        let expiresAt: Date
    }

    private var entries: [Entry] = []

    private init() {}

    public func register(sessionKey: String, text: String, ttl: TimeInterval = 120) {
        let normalizedSessionKey = Self.normalizeSessionKey(sessionKey)
        let normalizedText = Self.normalizeText(text)
        guard !normalizedSessionKey.isEmpty, !normalizedText.isEmpty else { return }
        self.pruneExpired(now: Date())
        self.entries.append(
            Entry(
                sessionKey: normalizedSessionKey,
                text: normalizedText,
                expiresAt: Date().addingTimeInterval(max(5, ttl))))
    }

    public func consumeIfHidden(sessionKey: String, text: String) -> Bool {
        let normalizedSessionKey = Self.normalizeSessionKey(sessionKey)
        let normalizedText = Self.normalizeText(text)
        guard !normalizedSessionKey.isEmpty, !normalizedText.isEmpty else { return false }

        let now = Date()
        self.pruneExpired(now: now)
        guard let index = self.entries.firstIndex(where: {
            $0.sessionKey == normalizedSessionKey &&
                $0.text == normalizedText &&
                $0.expiresAt > now
        }) else {
            return false
        }

        self.entries.remove(at: index)
        return true
    }

    private func pruneExpired(now: Date) {
        self.entries.removeAll { $0.expiresAt <= now }
    }

    private static func normalizeSessionKey(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func normalizeText(_ value: String) -> String {
        value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }
}

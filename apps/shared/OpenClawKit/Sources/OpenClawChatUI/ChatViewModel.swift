import OpenClawKit
import Foundation
import Observation
import OSLog
import UniformTypeIdentifiers

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

private let chatUILogger = Logger(subsystem: "ai.openclaw", category: "OpenClawChatUI")

private struct ChatMessageStore {
    var messages: [OpenClawChatMessage] = []
    var streamingAssistantText: String?
    var sessionId: String?
    private(set) var messagesVersion: UInt64 = 0

    mutating func setMessages(_ messages: [OpenClawChatMessage]) {
        self.messages = messages
        self.messagesVersion &+= 1
    }

    mutating func appendLocalMessage(
        _ message: OpenClawChatMessage,
        trim: ([OpenClawChatMessage]) -> [OpenClawChatMessage],
        dedupe: ([OpenClawChatMessage]) -> [OpenClawChatMessage])
    {
        self.messages = trim(dedupe(self.messages + [message]))
        self.messagesVersion &+= 1
    }

    mutating func replaceMessage(
        id: UUID,
        with message: OpenClawChatMessage,
        trim: ([OpenClawChatMessage]) -> [OpenClawChatMessage],
        dedupe: ([OpenClawChatMessage]) -> [OpenClawChatMessage])
    {
        guard let index = self.messages.firstIndex(where: { $0.id == id }) else { return }
        self.messages[index] = message
        self.messages = trim(dedupe(self.messages))
        self.messagesVersion &+= 1
    }

    mutating func applyStreamingText(_ text: String?) -> Bool {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let next = (trimmed?.isEmpty == false) ? trimmed : nil
        guard self.streamingAssistantText != next else { return false }
        self.streamingAssistantText = next
        return true
    }

    mutating func clearStreaming() {
        self.streamingAssistantText = nil
    }

    mutating func clearSession() {
        self.messages = []
        self.streamingAssistantText = nil
        self.sessionId = nil
        self.messagesVersion &+= 1
    }
}

private struct ChatRunStore {
    var pendingRuns = Set<String>()
    var replaceMessagesOnRunRefresh = Set<String>()

    var pendingRunCount: Int {
        self.pendingRuns.count
    }

    mutating func insert(_ runId: String) {
        self.pendingRuns.insert(runId)
    }

    mutating func contains(_ runId: String) -> Bool {
        self.pendingRuns.contains(runId)
    }

    mutating func remove(_ runId: String) {
        self.pendingRuns.remove(runId)
    }

    mutating func removeAll() {
        self.pendingRuns.removeAll()
    }

    mutating func trackReplaceOnRefresh(_ runId: String) {
        self.replaceMessagesOnRunRefresh.insert(runId)
    }

    mutating func transferReplaceTracking(from previousRunId: String, to nextRunId: String) {
        guard self.replaceMessagesOnRunRefresh.remove(previousRunId) != nil else {
            return
        }
        self.replaceMessagesOnRunRefresh.insert(nextRunId)
    }

    mutating func clearReplaceTracking(_ runId: String) {
        self.replaceMessagesOnRunRefresh.remove(runId)
    }

    mutating func consumeReplaceTracking(_ runId: String?) -> Bool {
        guard let runId else { return false }
        return self.replaceMessagesOnRunRefresh.remove(runId) != nil
    }
}

private struct ChatToolStore {
    var pendingToolCallsById: [String: OpenClawChatPendingToolCall] = [:]

    var pendingToolCalls: [OpenClawChatPendingToolCall] {
        self.pendingToolCallsById.values.sorted { ($0.startedAt ?? 0) < ($1.startedAt ?? 0) }
    }

    mutating func clear() {
        self.pendingToolCallsById.removeAll()
    }

    mutating func start(
        toolCallId: String,
        name: String,
        args: AnyCodable?,
        startedAt: Double,
        phase: String? = "start",
        statusText: String? = nil,
        isError: Bool? = nil)
    {
        self.pendingToolCallsById[toolCallId] = OpenClawChatPendingToolCall(
            toolCallId: toolCallId,
            name: name,
            args: args,
            startedAt: startedAt,
            phase: phase,
            statusText: statusText,
            isError: isError)
    }

    mutating func update(
        toolCallId: String,
        name: String,
        args: AnyCodable?,
        startedAt: Double?,
        phase: String?,
        statusText: String?,
        isError: Bool?)
    {
        let existing = self.pendingToolCallsById[toolCallId]
        self.pendingToolCallsById[toolCallId] = OpenClawChatPendingToolCall(
            toolCallId: toolCallId,
            name: name,
            args: args ?? existing?.args,
            startedAt: startedAt ?? existing?.startedAt,
            phase: phase ?? existing?.phase,
            statusText: statusText ?? existing?.statusText,
            isError: isError ?? existing?.isError)
    }

    mutating func finish(toolCallId: String) {
        self.pendingToolCallsById[toolCallId] = nil
    }
}

private struct PendingSendDraft {
    let fingerprint: String
    let runId: String
    let draftInput: String
    let draftAttachments: [OpenClawPendingAttachment]
    let messageText: String
    let thinkingLevel: String
    let encodedAttachments: [OpenClawChatAttachmentPayload]
}

@MainActor
@Observable
public final class OpenClawChatViewModel {
    public static let defaultModelSelectionID = "__default__"
    public static let minimumRetainedMessages = 10
    public static let defaultMaxRetainedMessages = 120
    public static let retainedMessagesLimitStorageKey = "chat.retainedMessagesLimit"

    public static func normalizeRetainedMessagesLimit(_ limit: Int) -> Int {
        return min(max(limit, Self.minimumRetainedMessages), Self.defaultMaxRetainedMessages)
    }

    public private(set) var messages: [OpenClawChatMessage] = []
    public var input: String = ""
    public private(set) var thinkingLevel: String
    public private(set) var modelSelectionID: String = "__default__"
    public private(set) var modelChoices: [OpenClawChatModelChoice] = []
    public private(set) var isLoading = false
    public private(set) var isSending = false
    public private(set) var isAborting = false
    public var errorText: String?
    public var attachments: [OpenClawPendingAttachment] = []
    public private(set) var healthOK: Bool = false
    public private(set) var pendingRunCount: Int = 0

    public private(set) var sessionKey: String
    public private(set) var sessionId: String?
    public private(set) var streamingAssistantText: String?
    public private(set) var pendingToolCalls: [OpenClawChatPendingToolCall] = []
    public private(set) var sessions: [OpenClawChatSessionEntry] = []
    private let transport: any OpenClawChatTransport
    private let preferredSessionDisplayName: String?
    private let preferredSessionDisplayNameKey: String
    private var sessionDefaults: OpenClawChatSessionsDefaults?
    private let prefersExplicitThinkingLevel: Bool
    private let onThinkingLevelChanged: (@MainActor @Sendable (String) -> Void)?

    @ObservationIgnored
    private nonisolated(unsafe) var eventTask: Task<Void, Never>?
    private var messageStore = ChatMessageStore()
    private var runStore = ChatRunStore()
    private var toolStore = ChatToolStore()

    @ObservationIgnored
    private nonisolated(unsafe) var pendingRunTimeoutTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored
    private nonisolated(unsafe) var pendingHistoryRetryTask: Task<Void, Never>?
    @ObservationIgnored
    private nonisolated(unsafe) var pendingStreamingAssistantTextTask: Task<Void, Never>?
    @ObservationIgnored
    private var bufferedStreamingAssistantText: String?
    @ObservationIgnored
    private nonisolated(unsafe) var pendingPublishedChatStateTask: Task<Void, Never>?
    @ObservationIgnored
    private nonisolated(unsafe) var pendingToolStatePublishTask: Task<Void, Never>?
    @ObservationIgnored
    private var pendingSendDraft: PendingSendDraft?
    private var nextHistorySyncRequestID: UInt64 = 0
    private let pendingRunTimeoutMs: UInt64 = 120_000
    // Session switches can overlap in-flight picker patches, so stale completions
    // must compare against the latest request and latest desired value for that session.
    private var nextModelSelectionRequestID: UInt64 = 0
    private var latestModelSelectionRequestIDsBySession: [String: UInt64] = [:]
    private var latestModelSelectionIDsBySession: [String: String] = [:]
    private var lastSuccessfulModelSelectionIDsBySession: [String: String] = [:]
    private var inFlightModelPatchCountsBySession: [String: Int] = [:]
    private var modelPatchWaitersBySession: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var nextThinkingSelectionRequestID: UInt64 = 0
    private var latestThinkingSelectionRequestIDsBySession: [String: UInt64] = [:]
    private var latestThinkingLevelsBySession: [String: String] = [:]

    private static let maxCachedToolResultDetails = 24
    private var toolResultDetailCache: [String: String] = [:]
    private var toolResultDetailCacheOrder: [String] = []
    private var cachedModelDisplayLookup: [String: String] = [:]
    private var cachedModelDisplayLookupChoices: [OpenClawChatModelChoice] = []

    private let maxRetainedMessages: Int

    private var lastHealthPollAt: Date?
    private var publishedMessagesVersion: UInt64 = 0
    private var lastStreamingAssistantPublishAt: Date?
    private let streamingAssistantPublishInterval: TimeInterval = 0.12

    public init(
        sessionKey: String,
        transport: any OpenClawChatTransport,
        initialThinkingLevel: String? = nil,
        onThinkingLevelChanged: (@MainActor @Sendable (String) -> Void)? = nil,
        preferredSessionDisplayName: String? = nil,
        maxRetainedMessages: Int = OpenClawChatViewModel.defaultMaxRetainedMessages)
    {
        self.sessionKey = sessionKey
        self.transport = transport
        let trimmedPreferredSessionDisplayName = preferredSessionDisplayName?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.preferredSessionDisplayName =
            (trimmedPreferredSessionDisplayName?.isEmpty == false) ? trimmedPreferredSessionDisplayName : nil
        self.preferredSessionDisplayNameKey = sessionKey
        self.maxRetainedMessages = Self.normalizeRetainedMessagesLimit(maxRetainedMessages)
        let normalizedThinkingLevel = Self.normalizedThinkingLevel(initialThinkingLevel)
        self.thinkingLevel = normalizedThinkingLevel ?? "off"
        self.prefersExplicitThinkingLevel = normalizedThinkingLevel != nil
        self.onThinkingLevelChanged = onThinkingLevelChanged

        self.eventTask = Task { [weak self] in
            guard let self else { return }
            let stream = self.transport.events()
            for await evt in stream {
                if Task.isCancelled { return }
                await MainActor.run { [weak self] in
                    self?.handleTransportEvent(evt)
                }
            }
        }
    }

    private func syncPublishedChatState() {
        self.pendingPublishedChatStateTask?.cancel()
        self.pendingPublishedChatStateTask = Task { [weak self] in
            await Task.yield()
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.pendingPublishedChatStateTask = nil
                self.applyPublishedChatStateIfNeeded()
            }
        }
    }

    private func applyPublishedChatStateIfNeeded() {
        let nextMessagesVersion = self.messageStore.messagesVersion
        if self.publishedMessagesVersion != nextMessagesVersion {
            self.publishedMessagesVersion = nextMessagesVersion
            self.messages = self.messageStore.messages
        }

        let nextStreamingAssistantText = self.messageStore.streamingAssistantText
        if self.streamingAssistantText != nextStreamingAssistantText {
            self.streamingAssistantText = nextStreamingAssistantText
        }

        let nextSessionId = self.messageStore.sessionId
        if self.sessionId != nextSessionId {
            self.sessionId = nextSessionId
        }

        let nextPendingRunCount = self.runStore.pendingRunCount
        if self.pendingRunCount != nextPendingRunCount {
            self.pendingRunCount = nextPendingRunCount
        }

        let nextPendingToolCalls = self.toolStore.pendingToolCalls
        if self.pendingToolCalls != nextPendingToolCalls {
            self.pendingToolCalls = nextPendingToolCalls
        }
    }

    private func setStreamingAssistantText(_ text: String?) {
        let trimmed = text.map(ChatTextSafety.sanitizeStreamingText)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let next = (trimmed?.isEmpty == false) ? trimmed : nil

        guard let next else {
            self.clearStreamingAssistantText()
            return
        }

        if self.messageStore.streamingAssistantText == next,
           self.pendingStreamingAssistantTextTask == nil
        {
            return
        }

        self.bufferedStreamingAssistantText = next
        self.scheduleStreamingAssistantTextPublishIfNeeded()
    }

    private func scheduleStreamingAssistantTextPublishIfNeeded() {
        guard self.pendingStreamingAssistantTextTask == nil else { return }
        let now = Date()
        let elapsed = self.lastStreamingAssistantPublishAt.map { now.timeIntervalSince($0) } ?? self.streamingAssistantPublishInterval
        let delay = max(0, self.streamingAssistantPublishInterval - elapsed)
        let delayNanoseconds = UInt64(delay * 1_000_000_000)

        self.pendingStreamingAssistantTextTask = Task { [weak self] in
            if delayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: delayNanoseconds)
            }
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.pendingStreamingAssistantTextTask = nil
                let next = self.bufferedStreamingAssistantText
                self.bufferedStreamingAssistantText = nil
                self.lastStreamingAssistantPublishAt = Date()
                if self.messageStore.applyStreamingText(next) {
                    self.syncPublishedChatState()
                }
                if self.bufferedStreamingAssistantText != nil {
                    self.scheduleStreamingAssistantTextPublishIfNeeded()
                }
            }
        }
    }

    private func clearStreamingAssistantText() {
        self.pendingStreamingAssistantTextTask?.cancel()
        self.pendingStreamingAssistantTextTask = nil
        self.bufferedStreamingAssistantText = nil
        if self.messageStore.applyStreamingText(nil) {
            self.syncPublishedChatState()
        }
    }

    deinit {
        self.eventTask?.cancel()
        self.pendingHistoryRetryTask?.cancel()
        self.pendingStreamingAssistantTextTask?.cancel()
        self.pendingPublishedChatStateTask?.cancel()
        self.pendingToolStatePublishTask?.cancel()
        for (_, task) in self.pendingRunTimeoutTasks {
            task.cancel()
        }
    }

}

private extension OpenClawChatViewModel {
    public func load() {
        Task { await self.bootstrap() }
    }

    public func refresh() {
        Task { await self.bootstrap() }
    }

    public func send() {
        Task { await self.performSend() }
    }

    public func abort() {
        Task { await self.performAbort() }
    }

    public func refreshSessions(limit: Int? = nil) {
        Task { await self.fetchSessions(limit: limit) }
    }

    public func switchSession(to sessionKey: String) {
        Task { await self.performSwitchSession(to: sessionKey) }
    }

    public func selectThinkingLevel(_ level: String) {
        Task { await self.performSelectThinkingLevel(level) }
    }

    public func sendThinkingCommand(level: String) {
        let normalized = level.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }

        self.thinkingLevel = normalized
        self.onThinkingLevelChanged?(normalized)

        let previousInput = self.input
        let previousAttachments = self.attachments
        self.input = "/think \(normalized)"
        self.attachments = []

        Task {
            await self.performSend()
            self.input = previousInput
            self.attachments = previousAttachments
        }
    }

    public func selectModel(_ selectionID: String) {
        Task { await self.performSelectModel(selectionID) }
    }

    public var sessionChoices: [OpenClawChatSessionEntry] {
        let now = Date().timeIntervalSince1970 * 1000
        let cutoff = now - (24 * 60 * 60 * 1000)
        let sorted = self.sessions.sorted { ($0.updatedAt ?? 0) > ($1.updatedAt ?? 0) }
        let mainSessionKey = self.resolvedMainSessionKey

        var result: [OpenClawChatSessionEntry] = []
        var included = Set<String>()

        // Always show the resolved main session first, even if it hasn't been updated recently.
        if let main = sorted.first(where: { $0.key == mainSessionKey }) {
            result.append(main)
            included.insert(main.key)
        } else {
            result.append(self.placeholderSession(key: mainSessionKey))
            included.insert(mainSessionKey)
        }

        for entry in sorted {
            guard !included.contains(entry.key) else { continue }
            guard entry.key == self.sessionKey || !Self.isHiddenInternalSession(entry.key) else { continue }
            guard (entry.updatedAt ?? 0) >= cutoff else { continue }
            result.append(entry)
            included.insert(entry.key)
        }

        if !included.contains(self.sessionKey) {
            if let current = sorted.first(where: { $0.key == self.sessionKey }) {
                result.append(current)
            } else {
                result.append(self.placeholderSession(key: self.sessionKey))
            }
        }

        return result
    }

    private var resolvedMainSessionKey: String {
        let trimmed = self.sessionDefaults?.mainSessionKey?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty == false ? trimmed : nil) ?? "main"
    }

    private static func isHiddenInternalSession(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return trimmed == "onboarding" || trimmed.hasSuffix(":onboarding")
    }

    public var showsModelPicker: Bool {
        !self.modelChoices.isEmpty
    }

    public var defaultModelLabel: String {
        guard let defaultModelID = self.resolvedDefaultModelSelectionID
        else {
            return "Default model"
        }
        return "Default (\(self.modelLabel(for: defaultModelID)))"
    }

    public var resolvedDefaultModelSelectionID: String? {
        self.normalizedModelSelectionID(
            self.sessionDefaults?.model,
            provider: self.sessionDefaults?.modelProvider)
    }

    public var resolvedCurrentModelSelectionID: String? {
        let currentSession = self.activeSessionEntry
        return self.normalizedModelSelectionID(
            currentSession?.model,
            provider: currentSession?.modelProvider)
    }

    public var resolvedDisplayedModelSelectionID: String? {
        if let overrideSelectionID = self.cachedModelOverrideSelectionID(for: self.sessionKey) {
            return overrideSelectionID
        }
        return self.resolvedCurrentModelSelectionID
    }

    public func addAttachments(urls: [URL]) {
        Task { await self.loadAttachments(urls: urls) }
    }

    public func requestToolResultDetail(toolCallId: String) async -> String? {
        let trimmed = toolCallId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let cached = self.toolResultDetailCache[trimmed] {
            return cached
        }
        if let detail = Self.findToolResultDetail(in: self.messageStore.messages, toolCallId: trimmed) {
            self.cacheToolResultDetail(detail, for: trimmed)
            return detail
        }

        return nil
    }

    public func addImageAttachment(data: Data, fileName: String, mimeType: String) {
        Task { await self.addImageAttachment(url: nil, data: data, fileName: fileName, mimeType: mimeType) }
    }

    public func removeAttachment(_ id: OpenClawPendingAttachment.ID) {
        self.attachments.removeAll { $0.id == id }
    }

    public var canSend: Bool {
        let trimmed = self.input.trimmingCharacters(in: .whitespacesAndNewlines)
        return !self.isSending && self.pendingRunCount == 0 && (!trimmed.isEmpty || !self.attachments.isEmpty)
    }

    public var currentSessionDisplayName: String {
        if Self.matchesCurrentSessionKey(incoming: self.sessionKey, current: self.preferredSessionDisplayNameKey),
           let preferredSessionDisplayName
        {
            return preferredSessionDisplayName
        }

        let trimmed = self.activeSessionEntry?.displayName?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? self.sessionKey : trimmed
    }

    // MARK: - Internals

    private func bootstrap() async {
        let requestID = self.beginHistorySyncRequest()
        self.isLoading = true
        self.errorText = nil
        self.healthOK = false
        self.clearToolResultDetailCache()
        defer {
            if self.isCurrentHistorySyncRequest(requestID) {
                self.isLoading = false
            }
        }
        do {
            do {
                try await self.transport.setActiveSessionKey(self.sessionKey)
            } catch {
                // Best-effort only; send/health still work without push events.
            }

            let payload = try await self.transport.requestHistory(sessionKey: self.sessionKey)
            guard self.isCurrentHistorySyncRequest(requestID) else { return }
            let messages = Self.decodeMessages(payload.messages ?? []).filter {
                self.visibleMessage($0, sessionKey: payload.sessionKey) != nil
            }
            self.messageStore.setMessages(self.trimRetainedMessages(messages))
            self.messageStore.sessionId = payload.sessionId
            self.clearPendingRuns(reason: nil)
            self.toolStore.clear()
            self.clearStreamingAssistantText()
            self.syncPublishedChatState()
            if !self.prefersExplicitThinkingLevel,
               let level = Self.normalizedThinkingLevel(payload.thinkingLevel)
            {
                self.thinkingLevel = level
            }
            await self.pollHealthIfNeeded(force: true)
            await self.fetchSessions(limit: 50)
            await self.fetchModels()
            self.errorText = nil
        } catch {
            guard self.isCurrentHistorySyncRequest(requestID) else { return }
            self.errorText = error.localizedDescription
            chatUILogger.error("bootstrap failed \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func decodeChatEventMessage(_ raw: AnyCodable?) -> OpenClawChatMessage? {
        guard let raw,
              let decoded = try? ChatPayloadDecoding.decode(raw, as: OpenClawChatMessage.self)
        else {
            return nil
        }
        return ChatTextSafety.sanitizeInboundMessage(decoded)
    }

    private static func decodeMessages(_ raw: [AnyCodable]) -> [OpenClawChatMessage] {
        let decoded = raw.compactMap { item in
            (try? ChatPayloadDecoding.decode(item, as: OpenClawChatMessage.self))
                .map(ChatTextSafety.sanitizeInboundMessage)
        }
        return Self.dedupeMessages(decoded)
    }

    private static func dedupeMessages(_ messages: [OpenClawChatMessage]) -> [OpenClawChatMessage] {
        var result: [OpenClawChatMessage] = []
        result.reserveCapacity(messages.count)
        var seen = Set<String>()

        for message in messages {
            guard let key = Self.dedupeKey(for: message) else {
                result.append(message)
                continue
            }
            if seen.contains(key) { continue }
            seen.insert(key)
            result.append(message)
        }

        return result
    }

    private func trimRetainedMessages(_ messages: [OpenClawChatMessage]) -> [OpenClawChatMessage] {
        guard messages.count > self.maxRetainedMessages else {
            return messages
        }
        return Array(messages.suffix(self.maxRetainedMessages))
    }

    private func appendLocalMessage(_ message: OpenClawChatMessage) {
        self.messageStore.appendLocalMessage(message, trim: self.trimRetainedMessages, dedupe: Self.dedupeMessages)
        self.cacheToolResultDetails(in: message)
        self.syncPublishedChatState()
    }

    private func upsertRealtimeToolCallMessage(
        toolCallId: String,
        name: String,
        args: AnyCodable?,
        timestamp: Double,
        finished: Bool)
    {
        let normalizedToolCallId = toolCallId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedToolCallId.isEmpty else { return }

        if let existing = self.messageStore.messages.last(where: { message in
            message.toolCallId == normalizedToolCallId &&
                message.content.contains { content in
                    let kind = (content.type ?? "").lowercased()
                    return ["toolcall", "tool_call", "tooluse", "tool_use"].contains(kind)
                }
        }) {
            guard finished else { return }
            let alreadyHasResult = existing.content.contains { content in
                let kind = (content.type ?? "").lowercased()
                return (kind == "toolresult" || kind == "tool_result") && content.id == normalizedToolCallId
            }
            guard !alreadyHasResult else { return }

            var updatedContent = existing.content
            updatedContent.append(
                OpenClawChatMessageContent(
                    type: "tool_result",
                    text: nil,
                    thinking: nil,
                    thinkingSignature: nil,
                    mimeType: nil,
                    fileName: nil,
                    content: nil,
                    id: normalizedToolCallId,
                    name: name,
                    arguments: nil))

            self.messageStore.replaceMessage(
                id: existing.id,
                with: OpenClawChatMessage(
                    id: existing.id,
                    role: existing.role,
                    content: updatedContent,
                    timestamp: existing.timestamp ?? timestamp,
                    toolCallId: existing.toolCallId,
                    toolName: existing.toolName ?? name,
                    usage: existing.usage,
                    stopReason: existing.stopReason),
                trim: self.trimRetainedMessages,
                dedupe: Self.dedupeMessages)
            self.cacheToolResultDetails(in: self.messageStore.messages)
            self.syncPublishedChatState()
            return
        }

        var content: [OpenClawChatMessageContent] = [
            OpenClawChatMessageContent(
                type: "toolCall",
                text: nil,
                thinking: nil,
                thinkingSignature: nil,
                mimeType: nil,
                fileName: nil,
                content: nil,
                id: normalizedToolCallId,
                name: name,
                arguments: args),
        ]

        if finished {
            content.append(
                OpenClawChatMessageContent(
                    type: "tool_result",
                    text: nil,
                    thinking: nil,
                    thinkingSignature: nil,
                    mimeType: nil,
                    fileName: nil,
                    content: nil,
                    id: normalizedToolCallId,
                    name: name,
                    arguments: nil))
        }

        self.appendLocalMessage(
            OpenClawChatMessage(
                id: UUID(),
                role: "assistant",
                content: content,
                timestamp: timestamp,
                toolCallId: normalizedToolCallId,
                toolName: name))
    }

    private static func dedupeKey(for message: OpenClawChatMessage) -> String? {
        guard let timestamp = message.timestamp else { return nil }
        let text = message.content.compactMap(\.text).joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return "\(message.role)|\(timestamp)|\(text)"
    }

    private static func isSessionResetCommand(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return false }
        guard let command = trimmed.split(whereSeparator: \.isWhitespace).first else { return false }
        switch command.lowercased() {
        case "/new", "/reset", "/rest":
            return true
        default:
            return false
        }
    }

    private static func findToolResultDetail(in messages: [OpenClawChatMessage], toolCallId: String) -> String? {
        for message in messages.reversed() {
            if message.toolCallId == toolCallId {
                let detail = message.content.compactMap(\.text).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !detail.isEmpty {
                    return detail
                }
            }

            for content in message.content.reversed() {
                let kind = (content.type ?? "").lowercased()
                guard kind == "toolresult" || kind == "tool_result" else { continue }
                guard content.id == toolCallId else { continue }
                let detail = (content.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !detail.isEmpty {
                    return detail
                }
            }
        }
        return nil
    }

    private func performSend() async {
        chatUILogger.debug("performSend called, input='\(self.input)', isSending=\(self.isSending), pendingRunCount=\(self.pendingRunCount)")
        guard !self.isSending else { return }
        let trimmed = self.input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !self.attachments.isEmpty else { return }

        let sessionKey = self.sessionKey
        let resetsSession = Self.isSessionResetCommand(trimmed)
        if resetsSession {
            await self.performSlashCommand(trimmed)
            return
        }

        self.isSending = true
        self.errorText = nil
        let draftInput = self.input
        let draftAttachments = self.attachments
        let messageText = trimmed.isEmpty && !self.attachments.isEmpty ? "See attached." : trimmed
        let thinkingLevel = self.thinkingLevel
        let encodedAttachments = draftAttachments.map { att -> OpenClawChatAttachmentPayload in
            OpenClawChatAttachmentPayload(
                type: att.type,
                mimeType: att.mimeType,
                fileName: att.fileName,
                content: att.data.base64EncodedString())
        }
        let fingerprint = Self.sendDraftFingerprint(
            input: messageText,
            thinkingLevel: thinkingLevel,
            attachments: encodedAttachments)
        let reusedDraft = self.pendingSendDraft?.fingerprint == fingerprint ? self.pendingSendDraft : nil
        let runId = reusedDraft?.runId ?? UUID().uuidString
        let shouldAppendUserMessage = reusedDraft == nil
        //let resetsSession = Self.isSessionResetCommand(messageText)
        self.pendingSendDraft = PendingSendDraft(
            fingerprint: fingerprint,
            runId: runId,
            draftInput: draftInput,
            draftAttachments: draftAttachments,
            messageText: messageText,
            thinkingLevel: thinkingLevel,
            encodedAttachments: encodedAttachments)
        self.runStore.insert(runId)
        self.armPendingRunTimeout(runId: runId)
        self.toolStore.clear()
        self.clearStreamingAssistantText()
        if resetsSession {
            self.runStore.trackReplaceOnRefresh(runId)
        }
        self.syncPublishedChatState()
        await self.performSendNetwork(
            sessionKey: sessionKey,
            runId: runId,
            messageText: messageText,
            thinkingLevel: thinkingLevel,
            encodedAttachments: encodedAttachments,
            shouldAppendUserMessage: shouldAppendUserMessage,
            pendingSendDraft: self.pendingSendDraft)
    }

    private func performSlashCommand(_ message: String) async {
        self.isSending = true
        self.errorText = nil
        let draftInput = self.input
        let draftAttachments = self.attachments
        let messageText = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let runId = UUID().uuidString
        let resetsSession = Self.isSessionResetCommand(messageText)
        let pendingSendDraft = PendingSendDraft(
            fingerprint: Self.sendDraftFingerprint(
                input: messageText,
                thinkingLevel: "off",
                attachments: []),
            runId: runId,
            draftInput: draftInput,
            draftAttachments: draftAttachments,
            messageText: messageText,
            thinkingLevel: "off",
            encodedAttachments: [])
        self.pendingSendDraft = pendingSendDraft
        self.runStore.insert(runId)
        self.armPendingRunTimeout(runId: runId)
        self.toolStore.clear()
        self.clearStreamingAssistantText()
        if resetsSession {
            self.runStore.trackReplaceOnRefresh(runId)
        }
        self.syncPublishedChatState()
        defer { self.isSending = false }

        self.input = ""
        self.attachments = []
        await self.performSendNetwork(
            sessionKey: self.sessionKey,
            runId: runId,
            messageText: messageText,
            thinkingLevel: "off",
            encodedAttachments: [],
            shouldAppendUserMessage: true,
            pendingSendDraft: pendingSendDraft)
    }

    private func performSendNetwork(
        sessionKey: String,
        runId: String,
        messageText: String,
        thinkingLevel: String,
        encodedAttachments: [OpenClawChatAttachmentPayload],
        shouldAppendUserMessage: Bool,
        pendingSendDraft: PendingSendDraft?)
    async
    {
        defer { self.isSending = false }
        if shouldAppendUserMessage {
            var userContent: [OpenClawChatMessageContent] = []
            userContent.append(
                OpenClawChatMessageContent(
                    type: "text",
                    text: messageText,
                    thinking: nil,
                    thinkingSignature: nil,
                    mimeType: nil,
                    fileName: nil,
                    content: nil,
                    id: nil,
                    name: nil,
                    arguments: nil))
            for att in encodedAttachments {
                userContent.append(
                    OpenClawChatMessageContent(
                        type: att.type,
                        text: nil,
                        thinking: nil,
                        thinkingSignature: nil,
                        mimeType: att.mimeType,
                        fileName: att.fileName,
                        content: nil,
                        id: nil,
                        name: nil,
                        arguments: nil))
            }
            if !userContent.isEmpty {
                self.messageStore.appendLocalMessage(
                    OpenClawChatMessage(
                        id: UUID(),
                        role: "user",
                        content: userContent,
                        timestamp: Date().timeIntervalSince1970 * 1000),
                    trim: self.trimRetainedMessages,
                    dedupe: Self.dedupeMessages)
                self.cacheToolResultDetails(in: self.messageStore.messages)
                self.syncPublishedChatState()
            }
        }

        self.input = ""
        self.attachments = []

        do {
            await self.waitForPendingModelPatches(in: sessionKey)
            chatUILogger.debug("calling transport.sendMessage, message='\(messageText)'")
            let response = try await self.transport.sendMessage(
                sessionKey: sessionKey,
                message: messageText,
                thinking: thinkingLevel,
                idempotencyKey: runId,
                attachments: encodedAttachments)
            chatUILogger.debug("transport.sendMessage returned, runId=\(response.runId)")
            if response.runId != runId {
                self.clearPendingRun(runId)
                self.runStore.transferReplaceTracking(from: runId, to: response.runId)
                self.runStore.insert(response.runId)
                self.armPendingRunTimeout(runId: response.runId)
                self.syncPublishedChatState()
            }
            if let pendingSendDraft,
               self.pendingSendDraft?.fingerprint == pendingSendDraft.fingerprint
            {
                self.pendingSendDraft = nil
            }
        } catch {
            self.clearPendingRun(runId)
            self.runStore.clearReplaceTracking(runId)
            if let pendingSendDraft,
               self.pendingSendDraft?.fingerprint == pendingSendDraft.fingerprint
            {
                self.input = pendingSendDraft.draftInput
                self.attachments = pendingSendDraft.draftAttachments
                self.pendingSendDraft = nil
            }
            self.appendChatErrorMessage(error.localizedDescription)
            chatUILogger.error("chat.send failed \(error.localizedDescription, privacy: .public)")
        }
    }

    private func performAbort() async {
        guard !self.runStore.pendingRuns.isEmpty else { return }
        guard !self.isAborting else { return }
        self.isAborting = true
        defer { self.isAborting = false }

        let runIds = Array(self.runStore.pendingRuns)
        for runId in runIds {
            do {
                try await self.transport.abortRun(sessionKey: self.sessionKey, runId: runId)
            } catch {
                // Best-effort.
            }
        }
    }

    private func fetchSessions(limit: Int?) async {
        do {
            let res = try await self.transport.listSessions(limit: limit)
            self.sessions = res.sessions
            self.sessionDefaults = res.defaults
            self.syncSelectedModel()
        } catch {
            // Best-effort.
        }
    }

    private func fetchModels() async {
        do {
            self.modelChoices = try await self.transport.listModels()
            self.invalidateModelDisplayLookupCache()
            self.syncSelectedModel()
        } catch {
            // Best-effort.
        }
    }

    private func performSwitchSession(to sessionKey: String) async {
        let next = sessionKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !next.isEmpty else { return }
        guard next != self.sessionKey else { return }
        self.sessionKey = next
        self.clearToolResultDetailCache()
        self.modelSelectionID = Self.defaultModelSelectionID
        await self.bootstrap()
    }

    private func performSelectThinkingLevel(_ level: String) async {
        let next = Self.normalizedThinkingLevel(level) ?? "off"
        guard next != self.thinkingLevel else { return }

        let sessionKey = self.sessionKey
        self.thinkingLevel = next
        self.onThinkingLevelChanged?(next)
        self.nextThinkingSelectionRequestID &+= 1
        let requestID = self.nextThinkingSelectionRequestID
        self.latestThinkingSelectionRequestIDsBySession[sessionKey] = requestID
        self.latestThinkingLevelsBySession[sessionKey] = next

        do {
            try await self.transport.setSessionThinking(sessionKey: sessionKey, thinkingLevel: next)
            guard requestID == self.latestThinkingSelectionRequestIDsBySession[sessionKey] else {
                let latest = self.latestThinkingLevelsBySession[sessionKey] ?? next
                guard latest != next else { return }
                try? await self.transport.setSessionThinking(sessionKey: sessionKey, thinkingLevel: latest)
                return
            }
        } catch {
            guard sessionKey == self.sessionKey,
                  requestID == self.latestThinkingSelectionRequestIDsBySession[sessionKey]
            else { return }
            // Best-effort. Persisting the user's local preference matters more than a patch error here.
        }
    }

    private func performSelectModel(_ selectionID: String) async {
        let next = self.normalizedSelectionID(selectionID)
        guard next != self.modelSelectionID else { return }

        let sessionKey = self.sessionKey
        let previous = self.modelSelectionID
        let previousRequestID = self.latestModelSelectionRequestIDsBySession[sessionKey]
        self.nextModelSelectionRequestID &+= 1
        let requestID = self.nextModelSelectionRequestID
        let nextModelRef =
            next == Self.defaultModelSelectionID
            ? self.resolvedDefaultModelSelectionID
            : self.modelRef(forSelectionID: next)
        self.latestModelSelectionRequestIDsBySession[sessionKey] = requestID
        self.latestModelSelectionIDsBySession[sessionKey] = next
        self.beginModelPatch(for: sessionKey)
        self.modelSelectionID = next
        self.errorText = nil
        defer { self.endModelPatch(for: sessionKey) }

        do {
            try await self.transport.setSessionModel(
                sessionKey: sessionKey,
                model: nextModelRef)
            guard requestID == self.latestModelSelectionRequestIDsBySession[sessionKey] else {
                // Keep older successful patches as rollback state, but do not replay
                // stale UI/session state over a newer in-flight or completed selection.
                self.lastSuccessfulModelSelectionIDsBySession[sessionKey] = next
                return
            }
            self.applySuccessfulModelSelection(next, sessionKey: sessionKey, syncSelection: true)
        } catch {
            guard requestID == self.latestModelSelectionRequestIDsBySession[sessionKey] else { return }
            self.latestModelSelectionIDsBySession[sessionKey] = previous
            if let previousRequestID {
                self.latestModelSelectionRequestIDsBySession[sessionKey] = previousRequestID
            } else {
                self.latestModelSelectionRequestIDsBySession.removeValue(forKey: sessionKey)
            }
            if self.lastSuccessfulModelSelectionIDsBySession[sessionKey] == previous {
                self.applySuccessfulModelSelection(previous, sessionKey: sessionKey, syncSelection: sessionKey == self.sessionKey)
            }
            guard sessionKey == self.sessionKey else { return }
            self.modelSelectionID = previous
            self.errorText = error.localizedDescription
            chatUILogger.error("sessions.patch(model) failed \(error.localizedDescription, privacy: .public)")
        }
    }

    private func beginModelPatch(for sessionKey: String) {
        self.inFlightModelPatchCountsBySession[sessionKey, default: 0] += 1
    }

    private func endModelPatch(for sessionKey: String) {
        let remaining = max(0, (self.inFlightModelPatchCountsBySession[sessionKey] ?? 0) - 1)
        if remaining == 0 {
            self.inFlightModelPatchCountsBySession.removeValue(forKey: sessionKey)
            let waiters = self.modelPatchWaitersBySession.removeValue(forKey: sessionKey) ?? []
            for waiter in waiters {
                waiter.resume()
            }
            return
        }
        self.inFlightModelPatchCountsBySession[sessionKey] = remaining
    }

    private func waitForPendingModelPatches(in sessionKey: String) async {
        guard (self.inFlightModelPatchCountsBySession[sessionKey] ?? 0) > 0 else { return }
        await withCheckedContinuation { continuation in
            self.modelPatchWaitersBySession[sessionKey, default: []].append(continuation)
        }
    }

    private func placeholderSession(key: String) -> OpenClawChatSessionEntry {
        OpenClawChatSessionEntry(
            key: key,
            kind: nil,
            displayName: nil,
            surface: nil,
            subject: nil,
            room: nil,
            space: nil,
            updatedAt: nil,
            sessionId: nil,
            systemSent: nil,
            abortedLastRun: nil,
            thinkingLevel: nil,
            verboseLevel: nil,
            inputTokens: nil,
            outputTokens: nil,
            totalTokens: nil,
            modelProvider: nil,
            model: nil,
            contextTokens: nil)
    }

    private func syncSelectedModel() {
        if let overrideSelectionID = self.cachedModelOverrideSelectionID(for: self.sessionKey) {
            self.modelSelectionID = overrideSelectionID
            return
        }

        let currentSession = self.activeSessionEntry
        let explicitModelID = self.normalizedModelSelectionID(
            currentSession?.model,
            provider: currentSession?.modelProvider)
        if let explicitModelID {
            self.lastSuccessfulModelSelectionIDsBySession[self.sessionKey] = explicitModelID
            self.modelSelectionID = explicitModelID
            return
        }
        self.lastSuccessfulModelSelectionIDsBySession[self.sessionKey] = Self.defaultModelSelectionID
        self.modelSelectionID = Self.defaultModelSelectionID
    }

    private func normalizedSelectionID(_ selectionID: String) -> String {
        let trimmed = selectionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Self.defaultModelSelectionID }
        return trimmed
    }

    private func normalizedModelSelectionID(_ modelID: String?, provider: String? = nil) -> String? {
        guard let modelID else { return nil }
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if self.modelChoices.contains(where: { $0.selectionID == trimmed }) {
            return trimmed
        }

        let directModelMatches = self.modelChoices.filter { $0.modelID == trimmed }
        if directModelMatches.count == 1 {
            return directModelMatches[0].selectionID
        }

        if let provider = Self.normalizedProvider(provider) {
            let providerQualified = Self.providerQualifiedModelSelectionID(modelID: trimmed, provider: provider)
            if self.modelChoices.contains(where: { $0.selectionID == providerQualified }) {
                return providerQualified
            }
            if let exactProviderMatch = self.modelChoices.first(where: {
                $0.modelID == trimmed && Self.normalizedProvider($0.provider) == provider
            }) {
                return exactProviderMatch.selectionID
            }
            return trimmed.contains("/") ? trimmed : providerQualified
        }

        let matches = self.modelChoices.filter { $0.selectionID == trimmed || $0.modelID == trimmed }
        if matches.count == 1 {
            return matches[0].selectionID
        }
        return trimmed
    }

    private func modelRef(forSelectionID selectionID: String) -> String? {
        let normalized = self.normalizedSelectionID(selectionID)
        if normalized == Self.defaultModelSelectionID {
            return nil
        }
        return normalized
    }

    private func modelLabel(for modelID: String) -> String {
        let normalized = self.normalizedSelectionID(modelID)
        if normalized == Self.defaultModelSelectionID {
            return self.defaultModelLabel
        }
        if let match = self.modelChoices.first(where: { $0.selectionID == normalized || $0.modelID == normalized }) {
            return self.modelDisplayLabel(for: match)
        }
        return normalized
    }

    public func modelOptionLabel(_ choice: OpenClawChatModelChoice) -> String {
        self.modelDisplayLabel(for: choice)
    }

    private func modelDisplayLabel(for choice: OpenClawChatModelChoice) -> String {
        self.modelDisplayLookup()[choice.selectionID.lowercased()] ?? self.rawModelDisplayLabel(for: choice)
    }

    private func rawModelDisplayLabel(for choice: OpenClawChatModelChoice) -> String {
        let provider = choice.provider.trimmingCharacters(in: .whitespacesAndNewlines)
        return provider.isEmpty ? choice.modelID : "\(choice.modelID) · \(provider)"
    }

    private func resolvedModelCatalogName(for choice: OpenClawChatModelChoice) -> String {
        let alias = choice.alias?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !alias.isEmpty {
            return alias
        }
        let name = choice.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name
    }

    private func modelDisplayLookup() -> [String: String] {
        if self.cachedModelDisplayLookupChoices == self.modelChoices {
            return self.cachedModelDisplayLookup
        }

        var nameToValues: [String: Set<String>] = [:]
        var nameProviderToValues: [String: Set<String>] = [:]

        for choice in self.modelChoices {
            let name = self.resolvedModelCatalogName(for: choice)
            guard !name.isEmpty else { continue }

            let qualifiedKey = choice.selectionID.lowercased()
            let normalizedName = name.lowercased()
            let providerKey = "\(normalizedName)\u{0}\(Self.normalizedProvider(choice.provider) ?? "")"

            nameToValues[normalizedName, default: []].insert(qualifiedKey)
            nameProviderToValues[providerKey, default: []].insert(qualifiedKey)
        }

        var lookup: [String: String] = [:]
        for choice in self.modelChoices {
            let qualifiedKey = choice.selectionID.lowercased()
            let name = self.resolvedModelCatalogName(for: choice)
            guard !name.isEmpty else {
                lookup[qualifiedKey] = self.rawModelDisplayLabel(for: choice)
                continue
            }

            let normalizedName = name.lowercased()
            if (nameToValues[normalizedName]?.count ?? 0) <= 1 {
                lookup[qualifiedKey] = name
                continue
            }

            let normalizedProvider = Self.normalizedProvider(choice.provider)
            let providerKey = "\(normalizedName)\u{0}\(normalizedProvider ?? "")"
            if (nameProviderToValues[providerKey]?.count ?? 0) <= 1 {
                lookup[qualifiedKey] = normalizedProvider.map { "\(name) · \($0)" } ?? "\(name) · \(choice.modelID)"
                continue
            }

            lookup[qualifiedKey] = "\(name) · \(self.rawModelDisplayLabel(for: choice))"
        }

        self.cachedModelDisplayLookupChoices = self.modelChoices
        self.cachedModelDisplayLookup = lookup
        return lookup
    }

    private func invalidateModelDisplayLookupCache() {
        self.cachedModelDisplayLookupChoices.removeAll(keepingCapacity: false)
        self.cachedModelDisplayLookup.removeAll(keepingCapacity: false)
    }

    private func applySuccessfulModelSelection(_ selectionID: String, sessionKey: String, syncSelection: Bool) {
        self.lastSuccessfulModelSelectionIDsBySession[sessionKey] = selectionID
        let resolved = self.resolvedSessionModelIdentity(forSelectionID: selectionID)
        self.updateCurrentSessionModel(
            modelID: resolved.modelID,
            modelProvider: resolved.modelProvider,
            sessionKey: sessionKey,
            syncSelection: syncSelection)
    }

    private func resolvedSessionModelIdentity(forSelectionID selectionID: String) -> (modelID: String?, modelProvider: String?) {
        guard let modelRef = self.modelRef(forSelectionID: selectionID) else {
            return (nil, nil)
        }
        if let choice = self.modelChoices.first(where: { $0.selectionID == modelRef }) {
            return (choice.modelID, Self.normalizedProvider(choice.provider))
        }
        return (modelRef, nil)
    }

    private static func normalizedProvider(_ provider: String?) -> String? {
        let trimmed = provider?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmed, !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func providerQualifiedModelSelectionID(modelID: String, provider: String) -> String {
        let providerPrefix = "\(provider)/"
        if modelID.hasPrefix(providerPrefix) {
            return modelID
        }
        return "\(provider)/\(modelID)"
    }

    private var activeSessionEntry: OpenClawChatSessionEntry? {
        self.sessions.first { Self.matchesCurrentSessionKey(incoming: $0.key, current: self.sessionKey) }
    }

    private func cachedModelOverrideSelectionID(for sessionKey: String) -> String? {
        let latest = self.latestModelSelectionIDsBySession[sessionKey]
        let successful = self.lastSuccessfulModelSelectionIDsBySession[sessionKey]
        let cached = latest ?? successful
        let normalized = cached.map(self.normalizedSelectionID)
        guard let normalized else { return nil }
        if normalized == Self.defaultModelSelectionID {
            return nil
        }
        return normalized
    }

    private func updateCurrentSessionModel(
        modelID: String?,
        modelProvider: String?,
        sessionKey: String,
        syncSelection: Bool)
    {
        if let index = self.sessions.firstIndex(where: { $0.key == sessionKey }) {
            let current = self.sessions[index]
            self.sessions[index] = OpenClawChatSessionEntry(
                key: current.key,
                kind: current.kind,
                displayName: current.displayName,
                surface: current.surface,
                subject: current.subject,
                room: current.room,
                space: current.space,
                updatedAt: current.updatedAt,
                sessionId: current.sessionId,
                systemSent: current.systemSent,
                abortedLastRun: current.abortedLastRun,
                thinkingLevel: current.thinkingLevel,
                verboseLevel: current.verboseLevel,
                inputTokens: current.inputTokens,
                outputTokens: current.outputTokens,
                totalTokens: current.totalTokens,
                modelProvider: modelProvider,
                model: modelID,
                contextTokens: current.contextTokens)
        } else {
            let placeholder = self.placeholderSession(key: sessionKey)
            self.sessions.append(
                OpenClawChatSessionEntry(
                    key: placeholder.key,
                    kind: placeholder.kind,
                    displayName: placeholder.displayName,
                    surface: placeholder.surface,
                    subject: placeholder.subject,
                    room: placeholder.room,
                    space: placeholder.space,
                    updatedAt: placeholder.updatedAt,
                    sessionId: placeholder.sessionId,
                    systemSent: placeholder.systemSent,
                    abortedLastRun: placeholder.abortedLastRun,
                    thinkingLevel: placeholder.thinkingLevel,
                    verboseLevel: placeholder.verboseLevel,
                    inputTokens: placeholder.inputTokens,
                    outputTokens: placeholder.outputTokens,
                    totalTokens: placeholder.totalTokens,
                    modelProvider: modelProvider,
                    model: modelID,
                    contextTokens: placeholder.contextTokens))
        }
        if syncSelection {
            self.syncSelectedModel()
        }
    }

    private func handleTransportEvent(_ evt: OpenClawChatTransportEvent) {
        switch evt {
        case let .health(ok):
            self.healthOK = ok
        case .tick:
            Task { await self.pollHealthIfNeeded(force: false) }
        case let .chat(chat):
            self.handleChatEvent(chat)
        case let .agent(agent):
            self.handleAgentEvent(agent)
        case .seqGap:
            self.errorText = nil
            self.clearPendingRuns(reason: nil)
            self.clearStreamingAssistantText()
            Task {
                await self.pollHealthIfNeeded(force: true)
            }
        }
    }

    private func handleChatEvent(_ chat: OpenClawChatEventPayload) {
        let isOurRun = chat.runId.map { self.runStore.contains($0) } ?? false
        let snapshotMessage = Self.decodeChatEventMessage(chat.message)
        let visibleSnapshotMessage = snapshotMessage.flatMap { self.visibleMessage($0, sessionKey: chat.sessionKey) }

        // Gateway may publish canonical session keys (for example "agent:main:main")
        // even when this view currently uses an alias key (for example "main").
        // Never drop events for our own pending run on key mismatch, or the UI can stay
        // stuck at "thinking" until the user reopens and forces a history reload.
        if let sessionKey = chat.sessionKey,
           !Self.matchesCurrentSessionKey(incoming: sessionKey, current: self.sessionKey),
           !isOurRun
        {
            return
        }
        if !isOurRun {
            switch chat.state {
            case "final":
                self.toolStore.clear()
                if let visibleSnapshotMessage {
                    self.appendLocalMessage(visibleSnapshotMessage)
                    self.clearStreamingAssistantText()
                    self.syncPublishedChatState()
                    return
                }
                if self.appendStreamingAssistantTextAsFinalMessageIfNeeded() {
                    return
                }
                self.clearStreamingAssistantText()
                self.syncPublishedChatState()
            case "aborted", "error":
                self.toolStore.clear()
                self.clearStreamingAssistantText()
                if chat.state == "error" {
                    self.appendChatErrorMessage(chat.errorMessage ?? "Chat failed")
                }
                self.syncPublishedChatState()
            case "delta":
                if let snapshotMessage {
                    let text = snapshotMessage.content.compactMap(\.text).joined(separator: "\n")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        self.setStreamingAssistantText(text)
                    }
                }
            default:
                break
            }
            return
        }

        switch chat.state {
        case "final", "aborted", "error":
            if chat.state == "error" {
                self.errorText = chat.errorMessage ?? "Chat failed"
            }
            let replaceMessages = self.runStore.consumeReplaceTracking(chat.runId)
            if let runId = chat.runId {
                self.clearPendingRun(runId)
            } else if self.runStore.pendingRunCount <= 1 {
                self.clearPendingRuns(reason: nil)
            }
            self.toolStore.clear()
            if chat.state == "final" {
                if replaceMessages {
                    Task { await self.refreshHistoryAfterRun(replaceMessages: true) }
                    return
                }
                if let visibleSnapshotMessage {
                    self.appendLocalMessage(visibleSnapshotMessage)
                    self.clearStreamingAssistantText()
                    self.syncPublishedChatState()
                    return
                }
                Task { await self.refreshHistoryAfterRun(replaceMessages: false) }
                return
            }
            self.clearStreamingAssistantText()
            self.syncPublishedChatState()
        case "delta":
            if let snapshotMessage,
               let text = Self.primaryText(for: snapshotMessage),
               !text.isEmpty
            {
                self.setStreamingAssistantText(text)
            }
        default:
            break
        }
    }

    private func appendChatErrorMessage(_ text: String) {
        let trimmed = ChatTextSafety.sanitizeErrorText(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        self.appendLocalMessage(
            OpenClawChatMessage(
                id: UUID(),
                role: "assistant",
                content: [
                    OpenClawChatMessageContent(
                        type: "text",
                        text: trimmed,
                        thinking: nil,
                        thinkingSignature: nil,
                        mimeType: nil,
                        fileName: nil,
                        content: nil,
                        id: nil,
                        name: nil,
                        arguments: nil),
                ],
                timestamp: Date().timeIntervalSince1970 * 1000))
    }

    private func appendStreamingAssistantTextAsFinalMessageIfNeeded() -> Bool {
        let text = self.messageStore.streamingAssistantText?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else { return false }

        self.appendLocalMessage(
            OpenClawChatMessage(
                id: UUID(),
                role: "assistant",
                content: [
                    OpenClawChatMessageContent(
                        type: "text",
                        text: text,
                        thinking: nil,
                        thinkingSignature: nil,
                        mimeType: nil,
                        fileName: nil,
                        content: nil,
                        id: nil,
                        name: nil,
                        arguments: nil),
                ],
                timestamp: Date().timeIntervalSince1970 * 1000))
        self.clearStreamingAssistantText()
        return true
    }

    private static func primaryText(for message: OpenClawChatMessage) -> String? {
        let text = message.content.compactMap(\.text).joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private static func matchesCurrentSessionKey(incoming: String, current: String) -> Bool {
        let incomingNormalized = incoming.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let currentNormalized = current.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if incomingNormalized == currentNormalized {
            return true
        }
        // Common alias pair in operator clients: UI uses "main" while gateway emits canonical.
        if (incomingNormalized == "agent:main:main" && currentNormalized == "main") ||
            (incomingNormalized == "main" && currentNormalized == "agent:main:main")
        {
            return true
        }
        return false
    }

    private func handleAgentEvent(_ evt: OpenClawAgentEventPayload) {
        let isPendingRun = self.runStore.contains(evt.runId)
        let matchesLegacySessionScopedStream = self.messageStore.sessionId == evt.runId
        if !isPendingRun && !matchesLegacySessionScopedStream {
            return
        }

        switch evt.stream {
        case "assistant":
            if let text = evt.data["text"]?.value as? String {
                self.setStreamingAssistantText(text)
            }
        case "tool":
            guard let phase = Self.agentEventString(evt.data, keys: ["phase"]) else { return }
            guard let name = Self.agentEventString(evt.data, keys: ["name", "toolName", "tool"]) else { return }
            guard let toolCallId = Self.agentEventString(evt.data, keys: ["toolCallId", "toolcallid", "id"]) else { return }
            let eventTimestamp = evt.ts.map(Double.init) ?? Date().timeIntervalSince1970 * 1000
            let normalizedPhase = phase.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let args = evt.data["args"] ?? evt.data["arguments"]
            let statusText = Self.agentToolStatusText(evt.data, phase: normalizedPhase)
            if normalizedPhase == "start" {
                let wasEmpty = self.toolStore.pendingToolCallsById.isEmpty
                self.toolStore.start(
                    toolCallId: toolCallId,
                    name: name,
                    args: args,
                    startedAt: eventTimestamp,
                    phase: normalizedPhase,
                    statusText: statusText,
                    isError: false)
                self.upsertRealtimeToolCallMessage(
                    toolCallId: toolCallId,
                    name: name,
                    args: args,
                    timestamp: eventTimestamp,
                    finished: false)
                self.publishToolState(immediate: wasEmpty)
            } else if normalizedPhase == "result" {
                self.toolStore.finish(toolCallId: toolCallId)
                self.upsertRealtimeToolCallMessage(
                    toolCallId: toolCallId,
                    name: name,
                    args: nil,
                    timestamp: eventTimestamp,
                    finished: true)
                self.publishToolState(immediate: false)
            } else {
                let isErrorPhase = normalizedPhase == "error" || normalizedPhase == "failed"
                self.toolStore.update(
                    toolCallId: toolCallId,
                    name: name,
                    args: args,
                    startedAt: eventTimestamp,
                    phase: normalizedPhase,
                    statusText: statusText,
                    isError: isErrorPhase)
                self.publishToolState(immediate: false)
            }
        default:
            break
        }
    }

    private static func agentEventString(_ data: [String: AnyCodable], keys: [String]) -> String? {
        for key in keys {
            if let value = data[key]?.value as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
        }
        return nil
    }

    private static func agentToolStatusText(_ data: [String: AnyCodable], phase: String) -> String? {
        if let direct = Self.agentEventString(data, keys: ["statusText", "detail", "message", "error", "progress"]) {
            return direct
        }
        switch phase {
        case "start":
            return "Starting…"
        case "result":
            return "Completed"
        case "error", "failed":
            return "Failed"
        default:
            let trimmed = phase.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return trimmed.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    private func publishToolState(immediate: Bool) {
        self.pendingToolStatePublishTask?.cancel()
        self.pendingToolStatePublishTask = nil
        guard !immediate else {
            self.syncPublishedChatState()
            return
        }
        self.pendingToolStatePublishTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.pendingToolStatePublishTask = nil
                self.syncPublishedChatState()
            }
        }
    }

    private func beginHistorySyncRequest() -> UInt64 {
        self.nextHistorySyncRequestID &+= 1
        return self.nextHistorySyncRequestID
    }

    private func isCurrentHistorySyncRequest(_ requestID: UInt64) -> Bool {
        requestID == self.nextHistorySyncRequestID
    }

    private func visibleMessage(_ message: OpenClawChatMessage, sessionKey: String?) -> OpenClawChatMessage? {
        let normalizedSessionKey = (sessionKey ?? self.sessionKey).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedSessionKey.isEmpty else { return message }
        guard message.role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "user" else {
            return message
        }

        let text = message.content
            .compactMap(\.text)
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return message }

        if TalkHiddenMessageRegistry.shared.consumeIfHidden(sessionKey: normalizedSessionKey, text: text) {
            return nil
        }
        return message
    }

    private func clearToolResultDetailCache() {
        self.toolResultDetailCache.removeAll(keepingCapacity: false)
        self.toolResultDetailCacheOrder.removeAll(keepingCapacity: false)
    }

    private func cacheToolResultDetails(in messages: [OpenClawChatMessage]) {
        for message in messages {
            self.cacheToolResultDetails(in: message)
        }
    }

    private func cacheToolResultDetails(in message: OpenClawChatMessage) {
        let messageToolCallId = message.toolCallId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let messageDetail = message.content
            .compactMap(\.text)
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !messageToolCallId.isEmpty, !messageDetail.isEmpty {
            self.cacheToolResultDetail(messageDetail, for: messageToolCallId)
        }

        for content in message.content {
            let kind = (content.type ?? "").lowercased()
            guard kind == "toolresult" || kind == "tool_result" else { continue }
            let toolCallId = content.id?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let detail = (content.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !toolCallId.isEmpty, !detail.isEmpty else { continue }
            self.cacheToolResultDetail(detail, for: toolCallId)
        }
    }

    private func cacheToolResultDetail(_ detail: String, for toolCallId: String) {
        if self.toolResultDetailCache[toolCallId] == nil {
            self.toolResultDetailCacheOrder.append(toolCallId)
        }
        self.toolResultDetailCache[toolCallId] = detail

        while self.toolResultDetailCacheOrder.count > Self.maxCachedToolResultDetails {
            let evicted = self.toolResultDetailCacheOrder.removeFirst()
            self.toolResultDetailCache.removeValue(forKey: evicted)
        }
    }

    private func armPendingRunTimeout(runId: String) {
        self.pendingRunTimeoutTasks[runId]?.cancel()
        self.pendingRunTimeoutTasks[runId] = Task { [weak self] in
            let timeoutMs = await MainActor.run { self?.pendingRunTimeoutMs ?? 0 }
            try? await Task.sleep(nanoseconds: timeoutMs * 1_000_000)
            await MainActor.run { [weak self] in
                guard let self else { return }
                guard self.runStore.contains(runId) else { return }
                self.clearPendingRun(runId)
                if self.pendingSendDraft?.runId == runId {
                    self.pendingSendDraft = nil
                }
                self.errorText = "Timed out waiting for a reply; try again or refresh."
            }
        }
    }

    private func clearPendingRun(_ runId: String) {
        self.runStore.remove(runId)
        self.pendingRunTimeoutTasks[runId]?.cancel()
        self.pendingRunTimeoutTasks[runId] = nil
        self.syncPublishedChatState()
    }

    private func clearPendingRuns(reason: String?) {
        for runId in self.runStore.pendingRuns {
            self.pendingRunTimeoutTasks[runId]?.cancel()
        }
        self.pendingRunTimeoutTasks.removeAll()
        self.pendingHistoryRetryTask?.cancel()
        self.pendingHistoryRetryTask = nil
        self.pendingToolStatePublishTask?.cancel()
        self.pendingToolStatePublishTask = nil
        self.runStore.removeAll()
        self.pendingSendDraft = nil
        self.syncPublishedChatState()
        if let reason, !reason.isEmpty {
            self.errorText = reason
        }
    }

    private func pollHealthIfNeeded(force: Bool) async {
        if !force, let last = self.lastHealthPollAt, Date().timeIntervalSince(last) < 10 {
            return
        }
        self.lastHealthPollAt = Date()
        do {
            let ok = try await self.transport.requestHealth(timeoutMs: 5000)
            self.healthOK = ok
        } catch {
            self.healthOK = false
        }
    }

    private func refreshHistoryAfterRun(replaceMessages: Bool = false) async {
        let requestID = self.beginHistorySyncRequest()
        do {
            let payload = try await self.transport.requestHistory(sessionKey: self.sessionKey)
            guard self.isCurrentHistorySyncRequest(requestID) else { return }
            if !replaceMessages, self.hasActiveLiveChatOutput() {
                self.scheduleHistoryRetry()
                return
            }
            let incoming = Self.decodeMessages(payload.messages ?? []).filter {
                self.visibleMessage($0, sessionKey: payload.sessionKey) != nil
            }
            let previousMessages = self.messageStore.messages
            let hadStreamingAssistantText = self.messageStore.streamingAssistantText != nil
            let incomingLooksIncomplete = hadStreamingAssistantText &&
                !replaceMessages &&
                incoming.count < previousMessages.count
            if incomingLooksIncomplete {
                self.scheduleHistoryRetry()
                return
            }
            let refreshedMessages = replaceMessages
                ? Self.reconcileMessageIDs(previous: previousMessages, incoming: incoming)
                : Self.reconcileRunRefreshMessages(previous: previousMessages, incoming: incoming)
            self.messageStore.setMessages(self.trimRetainedMessages(refreshedMessages))
            self.messageStore.sessionId = payload.sessionId
            if !self.prefersExplicitThinkingLevel,
               let level = Self.normalizedThinkingLevel(payload.thinkingLevel)
            {
                self.thinkingLevel = level
            }
            self.clearStreamingAssistantText()
            self.syncPublishedChatState()
            self.pendingHistoryRetryTask?.cancel()
            self.pendingHistoryRetryTask = nil
        } catch {
            guard self.isCurrentHistorySyncRequest(requestID) else { return }
            chatUILogger.error("refresh history failed \(error.localizedDescription, privacy: .public)")
        }
    }

    private func hasActiveLiveChatOutput() -> Bool {
        self.isSending || self.runStore.pendingRunCount > 0 || self.messageStore.streamingAssistantText != nil
    }

    private func scheduleHistoryRetry() {
        self.pendingHistoryRetryTask?.cancel()
        self.pendingHistoryRetryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                Task { await self.refreshHistoryAfterRun() }
            }
        }
    }

    private func loadAttachments(urls: [URL]) async {
        for url in urls {
            do {
                let data = try await Task.detached { try Data(contentsOf: url) }.value
                await self.addImageAttachment(
                    url: url,
                    data: data,
                    fileName: url.lastPathComponent,
                    mimeType: Self.mimeType(for: url) ?? "application/octet-stream")
            } catch {
                await MainActor.run { self.errorText = error.localizedDescription }
            }
        }
    }

    private static func mimeType(for url: URL) -> String? {
        let ext = url.pathExtension
        guard !ext.isEmpty else { return nil }
        return (UTType(filenameExtension: ext) ?? .data).preferredMIMEType
    }

    private func addImageAttachment(url: URL?, data: Data, fileName: String, mimeType: String) async {
        if data.count > 5_000_000 {
            self.errorText = "Attachment \(fileName) exceeds 5 MB limit"
            return
        }

        let uti: UTType = {
            if let url {
                return UTType(filenameExtension: url.pathExtension) ?? .data
            }
            return UTType(mimeType: mimeType) ?? .data
        }()
        guard uti.conforms(to: .image) else {
            self.errorText = "Only image attachments are supported right now"
            return
        }

        let preview = Self.previewImage(data: data)
        self.attachments.append(
            OpenClawPendingAttachment(
                url: url,
                data: data,
                fileName: fileName,
                mimeType: mimeType,
                preview: preview))
    }

    private static func previewImage(data: Data) -> OpenClawPlatformImage? {
        #if canImport(AppKit)
        NSImage(data: data)
        #elseif canImport(UIKit)
        UIImage(data: data)
        #else
        nil
        #endif
    }

    private static func sendDraftFingerprint(
        input: String,
        thinkingLevel: String,
        attachments: [OpenClawChatAttachmentPayload]) -> String
    {
        let attachmentFingerprint = attachments.map { attachment in
            [
                attachment.type,
                attachment.mimeType,
                attachment.fileName,
                attachment.content,
            ].joined(separator: "\u{001F}")
        }.joined(separator: "\u{001E}")
        return [
            thinkingLevel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            input.trimmingCharacters(in: .whitespacesAndNewlines),
            attachmentFingerprint,
        ].joined(separator: "\u{001D}")
    }

    private static func normalizedThinkingLevel(_ level: String?) -> String? {
        guard let level else { return nil }
        let trimmed = level.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ["off", "minimal", "low", "medium", "high", "xhigh", "adaptive"].contains(trimmed) else {
            return nil
        }
        return trimmed
    }
    
    
    
    
    ///////////////////
    private static func reconcileMessageIDs(
        previous: [OpenClawChatMessage],
        incoming: [OpenClawChatMessage]) -> [OpenClawChatMessage]
    {
        var previousByDedupeKey: [String: UUID] = [:]
        for msg in previous {
            if let key = dedupeKey(for: msg) {
                previousByDedupeKey[key] = msg.id
            }
        }
        return incoming.map { msg in
            guard let key = dedupeKey(for: msg),
                  let existingID = previousByDedupeKey[key]
            else { return msg }
            return OpenClawChatMessage(
                id: existingID,
                role: msg.role,
                content: msg.content,
                timestamp: msg.timestamp,
                toolCallId: msg.toolCallId,
                toolName: msg.toolName,
                usage: msg.usage,
                stopReason: msg.stopReason)
        }
    }

    private static func reconcileRunRefreshMessages(
        previous: [OpenClawChatMessage],
        incoming: [OpenClawChatMessage]) -> [OpenClawChatMessage]
    {
        var incomingKeys = Set<String>()
        for msg in incoming {
            if let key = dedupeKey(for: msg) {
                incomingKeys.insert(key)
            }
        }
        let localOnly = previous.filter { msg in
            guard let key = dedupeKey(for: msg) else { return true }
            return !incomingKeys.contains(key)
        }
        return dedupeMessages(localOnly + incoming)
    }
    ///////////////////
    
    
}

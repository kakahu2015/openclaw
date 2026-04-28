import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

@MainActor
public struct OpenClawChatView: View {
    public enum Style {
        case standard
        case onboarding
    }

    private let viewModel: OpenClawChatViewModel
    @State private var showSessions = false
    @State private var hasPerformedInitialScroll = false
    @State private var isPerformingInitialScroll = false
    @State private var isPinnedToBottom = true
    @State private var lastUserMessageID: UUID?
    @State private var pendingStreamingScrollTask: Task<Void, Never>?
    @State private var cachedVisibleMessages: [OpenClawChatMessage] = []
    private let showsSessionSwitcher: Bool
    private let style: Style
    private let markdownVariant: ChatMarkdownVariant
    private let userAccent: Color?
    private let showsAssistantTrace: Bool
    private enum ScrollTarget: Hashable {
        case bottom
    }

    private enum Layout {
        #if os(macOS)
        static let outerPaddingHorizontal: CGFloat = 6
        static let outerPaddingVertical: CGFloat = 0
        static let composerPaddingHorizontal: CGFloat = 0
        static let stackSpacing: CGFloat = 0
        static let messageSpacing: CGFloat = 6
        static let messageListPaddingTop: CGFloat = 12
        static let messageListPaddingBottom: CGFloat = 16
        static let messageListPaddingHorizontal: CGFloat = 6
        #else
        static let outerPaddingHorizontal: CGFloat = 6
        static let outerPaddingVertical: CGFloat = 6
        static let composerPaddingHorizontal: CGFloat = 6
        static let stackSpacing: CGFloat = 6
        static let messageSpacing: CGFloat = 12
        static let messageListPaddingTop: CGFloat = 10
        static let messageListPaddingBottom: CGFloat = 6
        static let messageListPaddingHorizontal: CGFloat = 8
        #endif
    }

    private enum Limits {
        static let maxVisibleMessages = 50
    }

    public init(
        viewModel: OpenClawChatViewModel,
        showsSessionSwitcher: Bool = false,
        style: Style = .standard,
        markdownVariant: ChatMarkdownVariant = .standard,
        userAccent: Color? = nil,
        showsAssistantTrace: Bool = false)
    {
        self.viewModel = viewModel
        self.showsSessionSwitcher = showsSessionSwitcher
        self.style = style
        self.markdownVariant = markdownVariant
        self.userAccent = userAccent
        self.showsAssistantTrace = showsAssistantTrace
    }

    public var body: some View {
        ZStack {
            if self.style == .standard {
                OpenClawChatTheme.background
                    .ignoresSafeArea()
            }

            VStack(spacing: Layout.stackSpacing) {
                self.messageList
                    .padding(.horizontal, Layout.outerPaddingHorizontal)
                OpenClawChatComposer(
                    viewModel: self.viewModel,
                    style: self.style,
                    showsSessionSwitcher: self.showsSessionSwitcher)
                    .padding(.horizontal, Layout.composerPaddingHorizontal)
            }
            .padding(.vertical, Layout.outerPaddingVertical)
            .frame(maxWidth: .infinity)
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            self.refreshVisibleMessagesCache()
            self.viewModel.load()
        }
        .sheet(isPresented: self.$showSessions) {
            if self.showsSessionSwitcher {
                ChatSessionsSheet(viewModel: self.viewModel)
            } else {
                EmptyView()
            }
        }
    }

    private var messageList: some View {
        ZStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: Layout.messageSpacing) {
                        self.messageListRows
                        Color.clear
                            .frame(height: 1)
                            .id(ScrollTarget.bottom)
                    }
                    .padding(.top, Layout.messageListPaddingTop)
                    .padding(.horizontal, Layout.messageListPaddingHorizontal)
                }
                #if !os(macOS)
                .scrollDismissesKeyboard(.interactively)
                #endif
                .simultaneousGesture(
                    DragGesture(minimumDistance: 8).onChanged { value in
                        if value.translation.height > 0 {
                            self.isPinnedToBottom = false
                        }
                    })
                .onAppear {
                    if self.hasPerformedInitialScroll {
                        self.scrollToBottom(with: proxy, animated: false)
                    } else {
                        self.performInitialScrollIfNeeded(with: proxy)
                    }
                }
                .onChange(of: self.viewModel.isLoading) { _, isLoading in
                    guard !isLoading else { return }
                    self.performInitialScrollIfNeeded(with: proxy)
                }
                .onChange(of: self.viewModel.sessionKey) { _, _ in
                    self.hasPerformedInitialScroll = false
                    self.isPinnedToBottom = true
                    self.lastUserMessageID = nil
                    self.cachedVisibleMessages = []
                }
                .onChange(of: self.viewModel.messages) { _, _ in
                    self.refreshVisibleMessagesCache()
                    self.performInitialScrollIfNeeded(with: proxy)
                }
                .onChange(of: self.viewModel.isSending) { _, isSending in
                    guard isSending, self.hasPerformedInitialScroll else { return }
                    self.isPinnedToBottom = true
                    self.scrollToBottom(with: proxy)
                }
                .onChange(of: self.viewModel.messages.count) { _, _ in
                    guard self.hasPerformedInitialScroll else { return }
                    if let lastMessage = self.viewModel.messages.last,
                       lastMessage.role.lowercased() == "user",
                       lastMessage.id != self.lastUserMessageID {
                        self.lastUserMessageID = lastMessage.id
                        self.isPinnedToBottom = true
                        self.scrollToBottom(with: proxy)
                        return
                    }

                    guard self.isPinnedToBottom else { return }
                    self.scrollToBottom(with: proxy)
                }
                .onChange(of: self.viewModel.pendingRunCount) { _, _ in
                    guard self.hasPerformedInitialScroll, self.isPinnedToBottom else { return }
                    self.scrollToBottom(with: proxy)
                }
                #if !os(macOS)
                .onChange(of: self.viewModel.pendingToolCalls) { _, _ in
                    guard self.hasPerformedInitialScroll, self.isPinnedToBottom else { return }
                    self.scrollToBottom(with: proxy)
                }
                #endif
                .onChange(of: self.viewModel.streamingAssistantText) { _, _ in
                    self.scheduleStreamingScroll(with: proxy)
                }
                #if !os(macOS)
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                    self.stabilizeScrollForKeyboardTransition(proxy: proxy)
                }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { _ in
                    self.stabilizeScrollForKeyboardTransition(proxy: proxy)
                }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                    self.stabilizeScrollForKeyboardTransition(proxy: proxy)
                }
                #endif
                .onDisappear {
                    self.pendingStreamingScrollTask?.cancel()
                    self.pendingStreamingScrollTask = nil
                }
            }

            if self.viewModel.isLoading {
                ProgressView()
                    .controlSize(.large)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            self.messageListOverlay
        }
        // Ensure the message list claims vertical space on the first layout pass.
        .frame(maxHeight: .infinity, alignment: .top)
        .layoutPriority(1)
        .simultaneousGesture(
            TapGesture().onEnded {
                self.dismissKeyboardIfNeeded()
            })
    }

    @ViewBuilder
    private var messageListRows: some View {
        ChatMessageListRows(
            messages: self.visibleMessages,
            style: self.style,
            markdownVariant: self.markdownVariant,
            userAccent: self.userAccent,
            showsAssistantTrace: self.showsAssistantTrace,
            requestToolResultDetail: { toolCallId in
                await self.viewModel.requestToolResultDetail(toolCallId: toolCallId)
            })

        if !self.viewModel.pendingToolCalls.isEmpty {
            ChatPendingToolsBubble(toolCalls: self.viewModel.pendingToolCalls)
                .equatable()
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if self.viewModel.pendingRunCount > 0 {
            HStack {
                ChatTypingIndicatorBubble(style: self.style)
                    .equatable()
                Spacer(minLength: 0)
            }
        }

        if let text = self.viewModel.streamingAssistantText,
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            ChatStreamingAssistantBubble(
                text: text)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var visibleMessages: [OpenClawChatMessage] {
        self.cachedVisibleMessages
    }

    private func refreshVisibleMessagesCache() {
        self.cachedVisibleMessages = self.buildVisibleMessages(from: self.viewModel.messages)
    }

    private func buildVisibleMessages(from messages: [OpenClawChatMessage]) -> [OpenClawChatMessage] {
        let base: [OpenClawChatMessage]
        if self.style == .onboarding {
            guard let first = messages.first else { return [] }
            base = first.role.lowercased() == "user" ? Array(messages.dropFirst()) : messages
        } else {
            base = messages
        }
        let filtered = self.mergeToolResults(in: base).filter(self.shouldDisplayMessage(_:))
        if filtered.count <= Limits.maxVisibleMessages {
            return filtered
        }
        return Array(filtered.suffix(Limits.maxVisibleMessages))
    }

    #if !os(macOS)
    private func stabilizeScrollForKeyboardTransition(proxy: ScrollViewProxy) {
        guard self.hasPerformedInitialScroll else { return }
        guard self.isPinnedToBottom else { return }
        self.scrollToBottom(with: proxy, animated: false)
        DispatchQueue.main.async {
            self.scrollToBottom(with: proxy, animated: false)
        }
    }
    #endif

    private func scrollToBottom(with proxy: ScrollViewProxy, animated: Bool = true) {
        let action = {
            proxy.scrollTo(ScrollTarget.bottom, anchor: .bottom)
        }
        if animated {
            withAnimation(.snappy(duration: 0.22)) {
                action()
            }
        } else {
            withTransaction(Transaction(animation: nil)) {
                action()
            }
        }
    }

    private func scheduleStreamingScroll(with proxy: ScrollViewProxy) {
        self.pendingStreamingScrollTask?.cancel()
        self.pendingStreamingScrollTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            guard self.hasPerformedInitialScroll, self.isPinnedToBottom else { return }
            self.scrollToBottom(with: proxy, animated: false)
        }
    }

    private func performInitialScrollIfNeeded(with proxy: ScrollViewProxy) {
        guard !self.hasPerformedInitialScroll, !self.isPerformingInitialScroll else { return }
        guard !self.viewModel.isLoading else { return }
        guard !self.visibleMessages.isEmpty
            || self.viewModel.pendingRunCount > 0
            || (self.viewModel.streamingAssistantText.map {
                AssistantTextParser.hasVisibleContent(in: $0, includeThinking: self.showsAssistantTrace)
            } ?? false)
        else {
            return
        }

        self.isPerformingInitialScroll = true
        self.isPinnedToBottom = true
        Task { @MainActor in
            self.scrollToBottom(with: proxy, animated: false)
            await Task.yield()
            self.scrollToBottom(with: proxy, animated: false)
            await Task.yield()
            self.scrollToBottom(with: proxy, animated: false)
            self.hasPerformedInitialScroll = true
            self.isPerformingInitialScroll = false
        }
    }

    @ViewBuilder
    private var messageListOverlay: some View {
        if self.viewModel.isLoading {
            EmptyView()
        } else if let error = self.activeErrorText {
            let presentation = self.errorPresentation(for: error)
            if self.hasVisibleMessageListContent {
                VStack(spacing: 0) {
                    ChatNoticeBanner(
                        systemImage: presentation.systemImage,
                        title: presentation.title,
                        message: error,
                        tint: presentation.tint,
                        dismiss: { self.viewModel.errorText = nil },
                        refresh: { self.viewModel.refresh() })
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.top, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                ChatNoticeCard(
                    systemImage: presentation.systemImage,
                    title: presentation.title,
                    message: error,
                    tint: presentation.tint,
                    actionTitle: "Refresh",
                    action: { self.viewModel.refresh() })
                    .padding(.horizontal, 24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if self.showsEmptyState {
            ChatNoticeCard(
                systemImage: "bubble.left.and.bubble.right.fill",
                title: self.emptyStateTitle,
                message: self.emptyStateMessage,
                tint: .accentColor,
                actionTitle: nil,
                action: nil)
                .padding(.horizontal, 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var activeErrorText: String? {
        guard let text = self.viewModel.errorText?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !text.isEmpty
        else {
            return nil
        }
        return text
    }

    private var hasVisibleMessageListContent: Bool {
        if !self.visibleMessages.isEmpty {
            return true
        }
        if let text = self.viewModel.streamingAssistantText,
           AssistantTextParser.hasVisibleContent(in: text, includeThinking: self.showsAssistantTrace)
        {
            return true
        }
        if self.viewModel.pendingRunCount > 0 {
            return true
        }
        return false
    }

    private var showsEmptyState: Bool {
        self.viewModel.messages.isEmpty &&
            !(self.viewModel.streamingAssistantText.map {
                AssistantTextParser.hasVisibleContent(in: $0, includeThinking: self.showsAssistantTrace)
            } ?? false) &&
            self.viewModel.pendingRunCount == 0
    }

    private var emptyStateTitle: String {
        #if os(macOS)
        "Web Chat"
        #else
        "Chat"
        #endif
    }

    private var emptyStateMessage: String {
        #if os(macOS)
        "Type a message below to start.\nReturn sends • Shift-Return adds a line break."
        #else
        "Type a message below to start."
        #endif
    }

    private func errorPresentation(for error: String) -> (title: String, systemImage: String, tint: Color) {
        let lower = error.lowercased()
        if lower.contains("not connected") || lower.contains("socket") {
            return ("Disconnected", "wifi.slash", .orange)
        }
        if lower.contains("timed out") {
            return ("Timed out", "clock.badge.exclamationmark", .orange)
        }
        return ("Error", "exclamationmark.triangle.fill", .orange)
    }

    private func mergeToolResults(in messages: [OpenClawChatMessage]) -> [OpenClawChatMessage] {
        var result: [OpenClawChatMessage] = []
        result.reserveCapacity(messages.count)

        for message in messages {
            guard self.isToolResultMessage(message) else {
                result.append(message)
                continue
            }

            guard let toolCallId = message.toolCallId,
                  let last = result.last,
                  self.toolCallIds(in: last).contains(toolCallId)
            else {
                result.append(message)
                continue
            }

            let toolText = self.toolResultText(from: message)
            if toolText.isEmpty {
                continue
            }

            var content = last.content
            content.append(
                OpenClawChatMessageContent(
                    type: "tool_result",
                    text: toolText,
                    thinking: nil,
                    thinkingSignature: nil,
                    mimeType: nil,
                    fileName: nil,
                    content: nil,
                    id: toolCallId,
                    name: message.toolName,
                    arguments: nil))

            let merged = OpenClawChatMessage(
                id: last.id,
                role: last.role,
                content: content,
                timestamp: last.timestamp,
                toolCallId: last.toolCallId,
                toolName: last.toolName,
                usage: last.usage,
                stopReason: last.stopReason)
            result[result.count - 1] = merged
        }

        return result
    }

    private func isToolResultMessage(_ message: OpenClawChatMessage) -> Bool {
        let role = message.role.lowercased()
        return role == "toolresult" || role == "tool_result"
    }

    private func shouldDisplayMessage(_ message: OpenClawChatMessage) -> Bool {
        if self.hasInlineAttachments(in: message) {
            return true
        }
        if !self.toolCalls(in: message).isEmpty {
            return true
        }
        let inlineToolResults = self.inlineToolResults(in: message)
        if !inlineToolResults.isEmpty {
            return true
        }
        if self.isToolResultMessage(message) {
            return true
        }

        let primaryText = self.primaryText(in: message)
        if !primaryText.isEmpty {
            if message.role.lowercased() == "user" {
                return true
            }
            if AssistantTextParser.hasVisibleContent(in: primaryText, includeThinking: self.showsAssistantTrace) {
                return true
            }
        }

        guard self.showsAssistantTrace else {
            return false
        }

        return false
    }

    private func primaryText(in message: OpenClawChatMessage) -> String {
        let parts = message.content.compactMap { content -> String? in
            let kind = (content.type ?? "text").lowercased()
            guard kind == "text" || kind.isEmpty else { return nil }
            return content.text
        }
        return parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func hasInlineAttachments(in message: OpenClawChatMessage) -> Bool {
        message.content.contains { content in
            switch content.type ?? "text" {
            case "file", "attachment":
                true
            default:
                false
            }
        }
    }

    private func toolCalls(in message: OpenClawChatMessage) -> [OpenClawChatMessageContent] {
        message.content.filter { content in
            let kind = (content.type ?? "").lowercased()
            if ["toolcall", "tool_call", "tooluse", "tool_use"].contains(kind) {
                return true
            }
            return content.name != nil && content.arguments != nil
        }
    }

    private func inlineToolResults(in message: OpenClawChatMessage) -> [OpenClawChatMessageContent] {
        message.content.filter { content in
            let kind = (content.type ?? "").lowercased()
            return kind == "toolresult" || kind == "tool_result"
        }
    }

    private func toolCallIds(in message: OpenClawChatMessage) -> Set<String> {
        var ids = Set<String>()
        for content in self.toolCalls(in: message) {
            if let id = content.id {
                ids.insert(id)
            }
        }
        if let toolCallId = message.toolCallId {
            ids.insert(toolCallId)
        }
        return ids
    }

    private func toolResultText(from message: OpenClawChatMessage) -> String {
        self.primaryText(in: message)
    }

    private func dismissKeyboardIfNeeded() {
        #if canImport(UIKit)
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil)
        #endif
    }
}

private struct ChatMessageListRows: View {
    let messages: [OpenClawChatMessage]
    let style: OpenClawChatView.Style
    let markdownVariant: ChatMarkdownVariant
    let userAccent: Color?
    let showsAssistantTrace: Bool
    let requestToolResultDetail: @MainActor @Sendable (String) async -> String?

    var body: some View {
        ForEach(self.messages) { msg in
            ChatMessageBubble(
                message: msg,
                style: self.style,
                markdownVariant: self.markdownVariant,
                userAccent: self.userAccent,
                showsAssistantTrace: self.showsAssistantTrace,
                requestToolResultDetail: self.requestToolResultDetail)
                .frame(
                    maxWidth: .infinity,
                    alignment: msg.role.lowercased() == "user" ? .trailing : .leading)
        }
    }
}

private struct ChatNoticeCard: View {
    let systemImage: String
    let title: String
    let message: String
    let tint: Color
    let actionTitle: String?
    let action: (() -> Void)?

    var body: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(self.tint.opacity(0.16))
                Image(systemName: self.systemImage)
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(self.tint)
            }
            .frame(width: 52, height: 52)

            Text(self.title)
                .font(.headline)

            Text(self.message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(4)
                .frame(maxWidth: 360)

            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        }
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(OpenClawChatTheme.subtleCard)
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)))
        .shadow(color: .black.opacity(0.14), radius: 18, y: 8)
    }
}

private struct ChatNoticeBanner: View {
    let systemImage: String
    let title: String
    let message: String
    let tint: Color
    let dismiss: () -> Void
    let refresh: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: self.systemImage)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(self.tint)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                Text(self.title)
                    .font(.caption.weight(.semibold))

                Text(self.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 0)

            Button(action: self.refresh) {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Refresh")

            Button(action: self.dismiss) {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Dismiss")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(OpenClawChatTheme.subtleCard)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)))
    }
}

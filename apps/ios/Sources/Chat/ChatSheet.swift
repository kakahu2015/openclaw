import Foundation
import OpenClawChatUI
import OpenClawKit
import SwiftUI

struct ChatSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var viewModel: OpenClawChatViewModel
    private let userAccent: Color?
    private let agentName: String?

    init(gateway: GatewayNodeSession, sessionKey: String, agentName: String? = nil, userAccent: Color? = nil) {
        let transport = IOSGatewayChatTransport(gateway: gateway)
        let limit = Self.loadRetainedMessagesLimit()
        self._viewModel = State(
            initialValue: OpenClawChatViewModel(
                sessionKey: sessionKey,
                transport: transport,
                preferredSessionDisplayName: agentName,
                maxRetainedMessages: limit))
        self.userAccent = userAccent
        self.agentName = agentName
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            OpenClawChatView(
                viewModel: self.viewModel,
                showsSessionSwitcher: true,
                userAccent: self.userAccent)

            Button {
                self.dismiss()
            } label: {
                Image(systemName: "xmark")
                    .padding(10)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .accessibilityLabel("Close")
            .padding(.top, 12)
            .padding(.trailing, 12)
        }
        .ignoresSafeArea(edges: .top)
        .execApprovalPromptDialog()
    }

    private static func loadRetainedMessagesLimit() -> Int {
        let defaults = UserDefaults.standard
        if let stored = defaults.object(
            forKey: OpenClawChatViewModel.retainedMessagesLimitStorageKey) as? Int
        {
            return OpenClawChatViewModel.normalizeRetainedMessagesLimit(stored)
        }
        return OpenClawChatViewModel.defaultMaxRetainedMessages
    }
}

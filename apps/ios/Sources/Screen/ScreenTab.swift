import OpenClawKit
import SwiftUI

struct ScreenTab: View {
    @Environment(NodeAppModel.self) private var appModel

    var body: some View {
        ZStack(alignment: .top) {
            if self.appModel.screen.isShowingA2UI {
                NativeA2UIScreenView(
                    state: self.appModel.screen.a2uiState,
                    dispatchAction: { action in
                        await self.appModel.screen.dispatchA2UIAction(action)
                    })
                    .ignoresSafeArea(.container, edges: [.top, .leading, .trailing])
            } else {
                NativeScreenHomeView(
                    payload: self.appModel.screen.homeCanvasState,
                    debugStatus: self.appModel.screen.nativeDebugStatus)
                    .ignoresSafeArea(.container, edges: [.top, .leading, .trailing])
            }
        }
        .overlay(alignment: .top) {
            if let errorText = self.appModel.screen.errorText,
               !errorText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                Text(errorText)
                    .font(.footnote)
                    .padding(10)
                    .background(.thinMaterial)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding()
            }
        }
    }

    // Navigation is agent-driven; no local URL bar here.
}

private struct NativeScreenHomeView: View {
    let payload: HomeCanvasPayload?
    let debugStatus: NativeScreenDebugStatus?

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
    ]

    private var state: HomeCanvasPayload {
        self.payload ?? HomeCanvasPayload(
            gatewayState: "offline",
            eyebrow: "Welcome to KeyClaw",
            title: "Your phone stays quiet until it is needed",
            subtitle: "Connect this device to load the live gateway overview.",
            gatewayLabel: "Gateway",
            activeAgentName: "Main",
            activeAgentBadge: "OC",
            activeAgentCaption: "Connect to load your agents",
            agentCount: 0,
            agents: [],
            footer: "When connected, the current gateway and available agents appear here.")
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                self.background

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 0) {
                        Spacer(minLength: 32)

                        VStack(alignment: .leading, spacing: 16) {
                            if let debugStatus {
                                NativeDebugStatusCard(status: debugStatus)
                            }

                            NativeHeroCard(payload: self.state)

                            if self.state.agents.isEmpty {
                                NativeEmptyStateCard(payload: self.state)
                            } else {
                                LazyVGrid(columns: self.columns, spacing: 12) {
                                    ForEach(self.state.agents, id: \.id) { agent in
                                        NativeAgentCard(agent: agent, accentColor: self.accentColor)
                                    }
                                }
                            }

                            NativeFooterCard(payload: self.state)
                        }
                        .frame(maxWidth: 760)
                        .frame(maxWidth: .infinity)

                        Spacer(minLength: 32)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 24)
                    .frame(minHeight: proxy.size.height)
                    .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private var background: some View {
        LinearGradient(
            colors: [
                Color(red: 0.03, green: 0.04, blue: 0.07),
                Color(red: 0.02, green: 0.03, blue: 0.05),
            ],
            startPoint: .top,
            endPoint: .bottom)
    }

    private var accentColor: Color {
        switch self.state.gatewayState {
        case "connected":
            return Color(red: 0.38, green: 0.84, blue: 0.55)
        case "connecting":
            return Color(red: 0.98, green: 0.82, blue: 0.33)
        case "error":
            return Color(red: 1.0, green: 0.46, blue: 0.44)
        default:
            return Color(red: 0.56, green: 0.77, blue: 1.0)
        }
    }
}

private struct NativeA2UIScreenView: View {
    let state: NativeA2UIState
    let dispatchAction: @MainActor (NativeA2UIAction) async -> Void

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.02, green: 0.03, blue: 0.05),
                    Color.black,
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing)

            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(self.state.title ?? "Canvas (A2UI)")
                            .font(.system(size: 30, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)

                        if let subtitle = self.state.subtitle, !subtitle.isEmpty {
                            Text(subtitle)
                                .font(.system(size: 15, weight: .medium, design: .rounded))
                                .foregroundStyle(Color.white.opacity(0.72))
                        } else {
                            Text("Native Swift renderer is active for A2UI push/reset commands.")
                                .font(.system(size: 15, weight: .medium, design: .rounded))
                                .foregroundStyle(Color.white.opacity(0.72))
                        }
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.white.opacity(0.06))
                    .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
                    )

                    NativeA2UIStatsCard(state: self.state)

                    if !self.state.actions.isEmpty {
                        NativeA2UIActionsCard(
                            actions: self.state.actions,
                            status: self.state.actionStatus,
                            dispatchAction: self.dispatchAction)
                    }

                    if self.state.surfaces.isEmpty {
                        NativeA2UIEmptyCard()
                    } else {
                        ForEach(self.state.surfaces) { surface in
                            NativeA2UISurfaceCard(surface: surface)
                        }
                    }

                    if let dataModelJSON = self.state.dataModelJSON, !dataModelJSON.isEmpty {
                        NativeA2UIJSONCard(json: dataModelJSON)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 18)
                .padding(.bottom, 110)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
        }
    }
}

private struct NativeA2UIActionsCard: View {
    let actions: [NativeA2UIAction]
    let status: NativeA2UIActionStatus
    let dispatchAction: @MainActor (NativeA2UIAction) async -> Void

    private let columns = [
        GridItem(.adaptive(minimum: 140, maximum: 220), spacing: 12),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                Text("Actions")
                    .font(.system(size: 18, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                Spacer(minLength: 0)
                if let message = self.status.message, !message.isEmpty {
                    Text(message)
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(self.statusColor)
                        .lineLimit(2)
                }
            }

            LazyVGrid(columns: self.columns, alignment: .leading, spacing: 12) {
                ForEach(self.actions) { action in
                    Button {
                        Task { await self.dispatchAction(action) }
                    } label: {
                        HStack(spacing: 8) {
                            Text(action.label)
                                .font(.system(size: 14, weight: .semibold, design: .rounded))
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                            if self.status.kind == .sending && self.status.actionID == action.id {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(.white)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                        .background(self.actionBackground(for: action))
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(self.actionBorder(for: action), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(self.status.kind == .sending && self.status.actionID == action.id)
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
        )
    }

    private var statusColor: Color {
        switch self.status.kind {
        case .sent:
            return Color(red: 0.38, green: 0.84, blue: 0.55)
        case .error:
            return Color(red: 1.0, green: 0.46, blue: 0.44)
        case .sending:
            return Color(red: 0.98, green: 0.82, blue: 0.33)
        case .idle:
            return Color.white.opacity(0.66)
        }
    }

    private func actionBackground(for action: NativeA2UIAction) -> Color {
        if self.status.actionID == action.id {
            switch self.status.kind {
            case .sent:
                return Color(red: 0.21, green: 0.43, blue: 0.29)
            case .error:
                return Color(red: 0.42, green: 0.18, blue: 0.18)
            case .sending:
                return Color(red: 0.41, green: 0.34, blue: 0.16)
            case .idle:
                break
            }
        }
        return Color.white.opacity(0.08)
    }

    private func actionBorder(for action: NativeA2UIAction) -> Color {
        if self.status.actionID == action.id {
            return self.statusColor.opacity(0.65)
        }
        return Color.white.opacity(0.1)
    }
}

private struct NativeA2UIStatsCard: View {
    let state: NativeA2UIState

    var body: some View {
        HStack(spacing: 12) {
            NativeA2UIMetricCard(label: "Messages", value: "\(self.state.lastMessageCount)")
            NativeA2UIMetricCard(label: "Surfaces", value: "\(self.state.surfaces.count)")
        }
    }
}

private struct NativeA2UIMetricCard: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(self.label)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(Color.white.opacity(0.52))
                .textCase(.uppercase)
                .tracking(0.9)
            Text(self.value)
                .font(.system(size: 24, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
        )
    }
}

private struct NativeA2UISurfaceCard: View {
    let surface: NativeA2UISurface

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(surface.id)
                .font(.system(size: 18, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)

            Text("Surface ops: \(surface.opCount)")
                .font(.system(size: 14, weight: .medium, design: .rounded))
                .foregroundStyle(Color.white.opacity(0.7))

            if let lastUpdatedAt = surface.lastUpdatedAt {
                Text("Last update: \(Self.formattedTimestamp(lastUpdatedAt))")
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(Color.white.opacity(0.55))
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
        )
    }

    private static func formattedTimestamp(_ value: Double) -> String {
        let seconds = value > 10_000_000_000 ? (value / 1000) : value
        let date = Date(timeIntervalSince1970: seconds)
        return Self.timestampFormatter.string(from: date)
    }

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .medium
        return formatter
    }()
}

private struct NativeA2UIEmptyCard: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("No surfaces")
                .font(.system(size: 18, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
            Text("The native A2UI renderer is ready, but the latest payload did not define any active surfaces.")
                .font(.system(size: 14, weight: .medium, design: .rounded))
                .foregroundStyle(Color.white.opacity(0.68))
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
        )
    }
}

private struct NativeA2UIJSONCard: View {
    let json: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Data Model")
                .font(.system(size: 18, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(self.json)
                    .font(.system(size: 12, weight: .regular, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.78))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
        )
    }
}

private struct NativeHeroCard: View {
    let payload: HomeCanvasPayload

    private var accentColor: Color {
        switch self.payload.gatewayState {
        case "connected":
            return Color(red: 0.38, green: 0.84, blue: 0.55)
        case "connecting":
            return Color(red: 0.98, green: 0.82, blue: 0.33)
        case "error":
            return Color(red: 1.0, green: 0.46, blue: 0.44)
        default:
            return Color(red: 0.56, green: 0.77, blue: 1.0)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                Circle()
                    .fill(self.accentColor)
                    .frame(width: 10, height: 10)
                    .shadow(color: self.accentColor.opacity(0.65), radius: 14)

                Text(self.payload.eyebrow)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.white.opacity(0.72))
                    .textCase(.uppercase)
                    .tracking(0.8)
            }

            Text(self.payload.title)
                .font(.system(size: 38, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .tracking(-1.3)

            Text(self.payload.subtitle)
                .font(.system(size: 16, weight: .medium, design: .rounded))
                .foregroundStyle(Color.white.opacity(0.72))
                .fixedSize(horizontal: false, vertical: true)

            HStack(alignment: .top, spacing: 12) {
                NativeMetaCard(
                    label: "Gateway",
                    value: self.payload.gatewayLabel,
                    subtitle: self.payload.gatewayState == "connected"
                        ? "\(self.payload.agentCount) agent\(self.payload.agentCount == 1 ? "" : "s") available"
                        : self.payload.activeAgentCaption)

                NativeMetaCard(
                    label: "Active Agent",
                    value: self.payload.activeAgentName,
                    subtitle: self.payload.activeAgentCaption,
                    badge: self.payload.activeAgentBadge)
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.12),
                            Color.white.opacity(0.05),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(Color.white.opacity(0.1), lineWidth: 1)
        )
    }
}

private struct NativeMetaCard: View {
    let label: String
    let value: String
    let subtitle: String
    var badge: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(self.label)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(Color.white.opacity(0.52))
                .textCase(.uppercase)
                .tracking(1.0)

            HStack(alignment: .top, spacing: 10) {
                if let badge, !badge.isEmpty {
                    Text(badge)
                        .font(.system(size: 18, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .frame(width: 42, height: 42)
                        .background(Color.white.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text(self.value)
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(2)

                    Text(self.subtitle)
                        .font(.system(size: 13, weight: .medium, design: .rounded))
                        .foregroundStyle(Color.white.opacity(0.66))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
        )
    }
}

private struct NativeAgentCard: View {
    let agent: HomeCanvasAgentCard
    let accentColor: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Text(self.agent.badge)
                    .font(.system(size: 18, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(self.agent.isActive ? self.accentColor.opacity(0.32) : Color.white.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                VStack(alignment: .leading, spacing: 4) {
                    Text(self.agent.name)
                        .font(.system(size: 17, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(2)

                    Text(self.agent.caption)
                        .font(.system(size: 13, weight: .medium, design: .rounded))
                        .foregroundStyle(Color.white.opacity(0.66))
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)
            }

            if self.agent.isActive {
                Text("Selected on this phone")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(self.accentColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(self.accentColor.opacity(0.14))
                    .clipShape(Capsule())
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 126, alignment: .topLeading)
        .background(Color.white.opacity(self.agent.isActive ? 0.1 : 0.06))
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(self.agent.isActive ? self.accentColor.opacity(0.7) : Color.white.opacity(0.08), lineWidth: 1)
        )
    }
}

private struct NativeEmptyStateCard: View {
    let payload: HomeCanvasPayload

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Agent Overview")
                .font(.system(size: 18, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)

            Text(
                self.payload.gatewayState == "connected"
                    ? "Your gateway is online. Agents will appear here as soon as the current scope reports them."
                    : "Connect this phone to your gateway and the live agent overview will appear here.")
                .font(.system(size: 15, weight: .medium, design: .rounded))
                .foregroundStyle(Color.white.opacity(0.7))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
        )
    }
}

private struct NativeFooterCard: View {
    let payload: HomeCanvasPayload

    var body: some View {
        Text(self.payload.footer)
            .font(.system(size: 13, weight: .medium, design: .rounded))
            .foregroundStyle(Color.white.opacity(0.56))
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct NativeDebugStatusCard: View {
    let status: NativeScreenDebugStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(self.status.title)
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)

            if let subtitle = self.status.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(Color.white.opacity(0.66))
                    .lineLimit(2)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.black.opacity(0.24))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
        )
    }
}

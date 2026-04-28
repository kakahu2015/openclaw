import OpenClawKit
import Observation
import UIKit

@MainActor
@Observable
final class ScreenController {
    var urlString: String = ""
    var errorText: String?
    var homeCanvasState: HomeCanvasPayload?
    var a2uiState = NativeA2UIState()

    /// Retained for compatibility; native iOS canvas does not emit web deep links.
    var onDeepLink: ((URL) -> Void)?
    var onA2UIAction: (([String: Any]) async -> NativeA2UIActionDispatchResult)?

    private var debugStatusEnabled: Bool = false
    private var debugStatusTitle: String?
    private var debugStatusSubtitle: String?

    init() {
        self.reload()
    }

    var isShowingWebContent: Bool {
        false
    }

    var isShowingA2UI: Bool {
        self.a2uiState.isPresented
    }

    var nativeDebugStatus: NativeScreenDebugStatus? {
        guard self.debugStatusEnabled else { return nil }
        let title = self.debugStatusTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let subtitle = self.debugStatusSubtitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let title, !title.isEmpty || !(subtitle ?? "").isEmpty else {
            if let subtitle, !subtitle.isEmpty {
                return NativeScreenDebugStatus(title: subtitle, subtitle: nil)
            }
            return nil
        }
        return NativeScreenDebugStatus(
            title: title.isEmpty ? (subtitle ?? "") : title,
            subtitle: subtitle?.isEmpty == true ? nil : subtitle)
    }

    func navigate(to urlString: String, trustA2UIActions: Bool = false) {
        _ = trustA2UIActions
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "/" {
            self.showDefaultCanvas()
            return
        }
        if let url = URL(string: trimmed),
           !url.isFileURL,
           let host = url.host,
           LoopbackHost.isLoopback(host)
        {
            self.showDefaultCanvas()
            return
        }
        self.showUnsupportedCanvas(urlString: trimmed)
    }

    func reload() {
        if self.urlString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.errorText = nil
        }
        self.applyDebugStatusIfNeeded()
    }

    func showDefaultCanvas() {
        self.urlString = ""
        self.errorText = nil
        self.a2uiState.deactivate()
        self.reload()
    }

    func showUnsupportedCanvas(urlString: String) {
        self.urlString = urlString
        self.errorText = "Canvas web content is no longer supported on iOS."
        self.a2uiState.deactivate()
        self.applyDebugStatusIfNeeded()
    }

    func resetA2UI() -> NativeA2UICommandResult {
        self.urlString = ""
        self.errorText = nil
        return self.a2uiState.reset()
    }

    func applyA2UIMessages(_ messages: [AnyCodable]) -> NativeA2UICommandResult {
        self.urlString = ""
        self.errorText = nil
        return self.a2uiState.apply(messages: messages)
    }

    func dispatchA2UIAction(_ action: NativeA2UIAction) async {
        self.a2uiState.beginDispatchingAction(action)
        let dispatchActionID = UUID().uuidString

        let result: NativeA2UIActionDispatchResult
        if let onA2UIAction {
            result = await onA2UIAction(action.requestBody(actionID: dispatchActionID))
        } else {
            result = NativeA2UIActionDispatchResult(ok: false, errorText: "missing native action handler")
        }

        self.a2uiState.finishDispatchingAction(action, result: result)
    }

    func setDebugStatusEnabled(_ enabled: Bool) {
        self.debugStatusEnabled = enabled
        self.applyDebugStatusIfNeeded()
    }

    func updateDebugStatus(title: String?, subtitle: String?) {
        self.debugStatusTitle = title
        self.debugStatusSubtitle = subtitle
        self.applyDebugStatusIfNeeded()
    }

    func applyDebugStatusIfNeeded() {
        // Native home canvas reads `nativeDebugStatus` directly.
    }

    func updateHomeCanvasState(_ payload: HomeCanvasPayload?) {
        self.homeCanvasState = payload
    }

    func applyHomeCanvasStateIfNeeded() {
        // Native home canvas reads `homeCanvasState` directly.
    }

    func eval(javaScript: String) async throws -> String {
        _ = javaScript
        throw self.unsupportedCanvasWebError()
    }

    func snapshotPNGBase64(maxWidth: CGFloat? = nil) async throws -> String {
        _ = maxWidth
        throw self.unsupportedCanvasWebError()
    }

    func snapshotBase64(
        maxWidth: CGFloat? = nil,
        format: OpenClawCanvasSnapshotFormat,
        quality: Double? = nil) async throws -> String
    {
        _ = maxWidth
        _ = format
        _ = quality
        throw self.unsupportedCanvasWebError()
    }

    func isTrustedCanvasUIURL(_ url: URL) -> Bool {
        _ = url
        return false
    }

    nonisolated static func parseA2UIActionBody(_ body: Any) -> [String: Any]? {
        if let dict = body as? [String: Any] { return dict.isEmpty ? nil : dict }
        if let str = body as? String,
           let data = str.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            return json.isEmpty ? nil : json
        }
        if let dict = body as? [AnyHashable: Any] {
            let mapped = dict.reduce(into: [String: Any]()) { acc, pair in
                guard let key = pair.key as? String else { return }
                acc[key] = pair.value
            }
            return mapped.isEmpty ? nil : mapped
        }
        return nil
    }

    private func unsupportedCanvasWebError() -> NSError {
        NSError(domain: "Screen", code: 4, userInfo: [
            NSLocalizedDescriptionKey: "CANVAS_WEB_UNSUPPORTED_ON_IOS",
        ])
    }
}

struct NativeScreenDebugStatus: Equatable {
    let title: String
    let subtitle: String?
}

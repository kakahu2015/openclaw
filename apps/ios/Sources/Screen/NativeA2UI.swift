import Foundation
import OpenClawKit

struct NativeA2UICommandResult: Codable {
    var ok: Bool
    var surfaces: [String]?

    init(ok: Bool = true, surfaces: [String]? = nil) {
        self.ok = ok
        self.surfaces = surfaces
    }
}

struct NativeA2UISurface: Identifiable, Equatable {
    var id: String
    var opCount: Int
    var lastUpdatedAt: Double?
}

struct NativeA2UIAction: Identifiable, Equatable {
    var id: String
    var name: String
    var label: String
    var surfaceId: String
    var sourceComponentId: String
    var context: AnyCodable?

    func requestBody(actionID: String) -> [String: Any] {
        var userAction: [String: Any] = [
            "id": actionID,
            "name": self.name,
            "surfaceId": self.surfaceId,
            "sourceComponentId": self.sourceComponentId,
        ]
        if let context {
            userAction["context"] = context.foundationValue
        }
        return ["userAction": userAction]
    }
}

struct NativeA2UIActionStatus: Equatable {
    enum Kind: Equatable {
        case idle
        case sending
        case sent
        case error
    }

    var actionID: String?
    var actionLabel: String?
    var message: String?
    var kind: Kind = .idle
}

struct NativeA2UIActionDispatchResult: Equatable {
    var ok: Bool
    var errorText: String?

    init(ok: Bool, errorText: String? = nil) {
        self.ok = ok
        self.errorText = errorText
    }
}

struct NativeA2UIState {
    var isPresented: Bool = false
    var surfaces: [NativeA2UISurface] = []
    var actions: [NativeA2UIAction] = []
    var dataModelJSON: String?
    var title: String?
    var subtitle: String?
    var lastMessageCount: Int = 0
    var actionStatus = NativeA2UIActionStatus()
    private var surfacesByID: [String: NativeA2UISurface] = [:]
    private static let maxDataModelPreviewCharacters = 16_000

    mutating func reset() -> NativeA2UICommandResult {
        self.isPresented = true
        self.surfaces = []
        self.actions = []
        self.surfacesByID = [:]
        self.dataModelJSON = nil
        self.title = nil
        self.subtitle = nil
        self.lastMessageCount = 0
        self.actionStatus = NativeA2UIActionStatus()
        return NativeA2UICommandResult(ok: true)
    }

    mutating func deactivate() {
        self.isPresented = false
        self.surfaces = []
        self.actions = []
        self.surfacesByID = [:]
        self.dataModelJSON = nil
        self.title = nil
        self.subtitle = nil
        self.lastMessageCount = 0
        self.actionStatus = NativeA2UIActionStatus()
    }

    mutating func apply(messages: [AnyCodable]) -> NativeA2UICommandResult {
        self.isPresented = true
        self.lastMessageCount = messages.count

        for message in messages {
            guard let payload = message.dictionaryValue else { continue }

            if let begin = payload["beginRendering"]?.dictionaryValue {
                let surfaceId = Self.surfaceID(from: begin)
                self.surfacesByID[surfaceId, default: NativeA2UISurface(id: surfaceId, opCount: 0, lastUpdatedAt: nil)]
                    .lastUpdatedAt = begin["timestamp"]?.doubleValue
                continue
            }

            if let update = payload["surfaceUpdate"]?.dictionaryValue {
                let surfaceId = Self.surfaceID(from: update)
                var surface = self.surfacesByID[
                    surfaceId,
                    default: NativeA2UISurface(id: surfaceId, opCount: 0, lastUpdatedAt: nil)
                ]
                surface.opCount = update["ops"]?.arrayValue?.count ?? surface.opCount
                surface.lastUpdatedAt = update["timestamp"]?.doubleValue ?? surface.lastUpdatedAt
                self.surfacesByID[surfaceId] = surface
                continue
            }

            if let dataModelUpdate = payload["dataModelUpdate"]?.dictionaryValue,
               let dataModel = dataModelUpdate["dataModel"]
            {
                self.dataModelJSON = Self.prettyJSONString(for: dataModel)
                let displayText = Self.extractDisplayText(in: dataModel)
                self.title = displayText.title
                self.subtitle = displayText.subtitle
                self.actions = Self.extractActions(from: dataModel)
                if !self.actions.contains(where: { $0.id == self.actionStatus.actionID }) {
                    self.actionStatus = NativeA2UIActionStatus()
                }
                continue
            }

            if let deleteSurface = payload["deleteSurface"]?.dictionaryValue {
                self.surfacesByID.removeValue(forKey: Self.surfaceID(from: deleteSurface))
            }
        }

        self.surfaces = self.surfacesByID.values.sorted { lhs, rhs in
            lhs.id.localizedCaseInsensitiveCompare(rhs.id) == .orderedAscending
        }
        return NativeA2UICommandResult(ok: true, surfaces: self.surfaces.map(\.id))
    }

    mutating func beginDispatchingAction(_ action: NativeA2UIAction) {
        self.actionStatus = NativeA2UIActionStatus(
            actionID: action.id,
            actionLabel: action.label,
            message: "Sending \(action.label)...",
            kind: .sending)
    }

    mutating func finishDispatchingAction(_ action: NativeA2UIAction, result: NativeA2UIActionDispatchResult) {
        self.actionStatus = NativeA2UIActionStatus(
            actionID: action.id,
            actionLabel: action.label,
            message: result.ok
                ? "Updated: \(action.label)"
                : (result.errorText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    ? "Failed: \(result.errorText!)"
                    : "Failed: \(action.label)"),
            kind: result.ok ? .sent : .error)
    }

    private static func surfaceID(from payload: [String: AnyCodable]) -> String {
        let trimmed = payload["surfaceId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "main" : trimmed
    }

    private static func prettyJSONString(for value: AnyCodable) -> String? {
        let foundation = value.foundationValue
        guard JSONSerialization.isValidJSONObject(foundation),
              let data = try? JSONSerialization.data(withJSONObject: foundation, options: [.prettyPrinted, .sortedKeys]),
              let string = String(data: data, encoding: .utf8)
        else {
            return nil
        }
        if string.count <= Self.maxDataModelPreviewCharacters {
            return string
        }
        let truncated = String(string.prefix(Self.maxDataModelPreviewCharacters))
        return "\(truncated)\n... (truncated)"
    }

    private static func extractDisplayText(in value: AnyCodable) -> (title: String?, subtitle: String?) {
        let titleKeys = Set(["title", "name", "heading"])
        let subtitleKeys = Set(["subtitle", "description", "body", "caption"])
        var title: String?
        var subtitle: String?

        func visit(_ current: AnyCodable) {
            guard title == nil || subtitle == nil else { return }

            if let dict = current.dictionaryValue {
                for (key, nested) in dict {
                    let lowered = key.lowercased()
                    if title == nil, titleKeys.contains(lowered) {
                        title = Self.normalizedString(from: nested)
                    } else if subtitle == nil, subtitleKeys.contains(lowered) {
                        subtitle = Self.normalizedString(from: nested)
                    }
                    guard title == nil || subtitle == nil else { return }
                }

                for nested in dict.values {
                    visit(nested)
                    guard title == nil || subtitle == nil else { return }
                }
                return
            }

            if let array = current.arrayValue {
                for item in array {
                    visit(item)
                    guard title == nil || subtitle == nil else { return }
                }
            }
        }

        visit(value)
        return (title, subtitle)
    }

    private static func normalizedString(from value: AnyCodable) -> String? {
        let trimmed = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmed, !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func normalizedString(from value: AnyCodable?) -> String? {
        guard let value else { return nil }
        return Self.normalizedString(from: value)
    }

    private static func normalizedNonEmpty(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmed, !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func extractActions(from value: AnyCodable) -> [NativeA2UIAction] {
        var actions: [NativeA2UIAction] = []
        var seen = Set<String>()

        func appendAction(
            name: String?,
            label: String?,
            surfaceId: String?,
            sourceComponentId: String?,
            context: AnyCodable?)
        {
            let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmedName.isEmpty else { return }
            let trimmedLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? trimmedName
            let resolvedLabel = trimmedLabel.isEmpty ? trimmedName : trimmedLabel
            let resolvedSurfaceId = Self.normalizedNonEmpty(surfaceId) ?? "main"
            let resolvedComponentId = Self.normalizedNonEmpty(sourceComponentId) ?? "-"
            let key = [
                trimmedName.lowercased(),
                resolvedLabel.lowercased(),
                resolvedSurfaceId.lowercased(),
                resolvedComponentId.lowercased(),
            ].joined(separator: "|")
            guard seen.insert(key).inserted else { return }
            actions.append(
                NativeA2UIAction(
                    id: key,
                    name: trimmedName,
                    label: resolvedLabel,
                    surfaceId: resolvedSurfaceId,
                    sourceComponentId: resolvedComponentId,
                    context: context))
        }

        func visit(_ current: AnyCodable, parentKey: String?, inheritedSurfaceId: String?) {
            if let dict = current.dictionaryValue {
                let localSurfaceId = Self.normalizedNonEmpty(dict["surfaceId"]?.stringValue)
                let resolvedSurfaceId = localSurfaceId ?? inheritedSurfaceId

                if let nestedAction = dict["action"] {
                    if let actionDict = nestedAction.dictionaryValue {
                        let labelValue = dict["label"] ?? dict["title"] ?? dict["text"] ?? actionDict["label"]
                        let sourceComponentValue = dict["sourceComponentId"] ?? dict["id"]
                        appendAction(
                            name: Self.normalizedString(from: actionDict["name"] ?? actionDict["action"] ?? nestedAction),
                            label: Self.normalizedString(from: labelValue),
                            surfaceId: resolvedSurfaceId,
                            sourceComponentId: Self.normalizedString(from: sourceComponentValue),
                            context: actionDict["context"])
                    } else {
                        let labelValue = dict["label"] ?? dict["title"] ?? dict["text"]
                        let sourceComponentValue = dict["sourceComponentId"] ?? dict["id"]
                        appendAction(
                            name: Self.normalizedString(from: nestedAction),
                            label: Self.normalizedString(from: labelValue),
                            surfaceId: resolvedSurfaceId,
                            sourceComponentId: Self.normalizedString(from: sourceComponentValue),
                            context: dict["context"])
                    }
                } else if parentKey == "actions" || parentKey == "buttons" {
                    let nameValue = dict["name"] ?? dict["action"]
                    let labelValue = dict["label"] ?? dict["title"] ?? dict["text"] ?? dict["name"]
                    let sourceComponentValue = dict["sourceComponentId"] ?? dict["id"]
                    appendAction(
                        name: Self.normalizedString(from: nameValue),
                        label: Self.normalizedString(from: labelValue),
                        surfaceId: resolvedSurfaceId,
                        sourceComponentId: Self.normalizedString(from: sourceComponentValue),
                        context: dict["context"])
                }

                for (key, nested) in dict {
                    visit(nested, parentKey: key.lowercased(), inheritedSurfaceId: resolvedSurfaceId)
                }
                return
            }

            if let array = current.arrayValue {
                for item in array {
                    visit(item, parentKey: parentKey, inheritedSurfaceId: inheritedSurfaceId)
                }
            }
        }

        visit(value, parentKey: nil, inheritedSurfaceId: nil)
        return actions
    }
}

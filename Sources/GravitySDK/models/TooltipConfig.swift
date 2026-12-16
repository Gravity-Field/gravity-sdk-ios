import Foundation

public enum TooltipDirection: String, Decodable {
    case top, bottom, left, right
    var vertical: Bool { self == .top || self == .bottom }
    var opposite: Self { switch self { case .top: return .bottom; case .bottom: return .top; case .left: return .right; case .right: return .left } }
}

public enum TooltipAlignment: String, Decodable { case start, center, end }

/// Tolerant per-field parsing preserves campaigns from older and newer servers.
public struct TooltipConfig: Decodable {
    public let position: String
    public let arrowPosition: TooltipAlignment
    public let distanceFromAnchor: Double
    public let arrowSize: Double
    public let dismissOnTapOutside: Bool
    public let autoDismissSeconds: Double
    public let showBackdrop: Bool
    public let backdropColor: String
    public let maxWidth: Double

    public init() { self.init(raw: [:]) }

    public init(from decoder: Decoder) throws {
        self.init(raw: try decoder.singleValueContainer().decode([String: JSONValue].self))
    }

    private init(raw d: [String: JSONValue]) {
        let position = d["position"]?.stringValue ?? "auto"
        self.position = ["auto", "top", "bottom", "left", "right"].contains(position) ? position : "auto"
        arrowPosition = TooltipAlignment(rawValue: d["arrowPosition"]?.stringValue ?? "") ?? .center
        distanceFromAnchor = tooltipDimension(d["distanceFromAnchor"], fallback: 8, zero: true)
        arrowSize = tooltipDimension(d["arrowSize"], fallback: 8)
        dismissOnTapOutside = d["dismissOnTapOutside"]?.boolValue ?? true
        autoDismissSeconds = tooltipDimension(d["autoDismissSeconds"], fallback: 0, zero: true)
        showBackdrop = d["showBackdrop"]?.boolValue ?? false
        backdropColor = tooltipColor(d["backdropColor"]) ?? "#0000004d"
        maxWidth = tooltipDimension(d["maxWidth"], fallback: 280)
    }
}

public struct TooltipPositioning: Decodable {
    public let direction: TooltipDirection
    public let alignment: TooltipAlignment
    public let offset: Double
    public let allowFlip: Bool
    public init(from decoder: Decoder) throws {
        let d = try decoder.singleValueContainer().decode([String: JSONValue].self)
        direction = TooltipDirection(rawValue: d["direction"]?.stringValue ?? "") ?? .bottom
        alignment = TooltipAlignment(rawValue: d["alignment"]?.stringValue ?? "") ?? .center
        offset = tooltipDimension(d["offset"], fallback: 8, zero: true)
        allowFlip = d["allowFlip"]?.boolValue ?? true
    }
}

public struct TooltipArrow: Decodable {
    public let width: Double?
    public let height: Double?
    public let alignment: TooltipAlignment?
    public let color: String?
    public init(from decoder: Decoder) throws {
        let d = try decoder.singleValueContainer().decode([String: JSONValue].self)
        let w = tooltipDimension(d["width"], fallback: 0)
        let h = tooltipDimension(d["height"], fallback: 0)
        width = w > 0 ? w : nil
        height = h > 0 ? h : nil
        alignment = TooltipAlignment(rawValue: d["alignment"]?.stringValue ?? "")
        color = tooltipColor(d["color"])
    }
}

internal func tooltipDimension(_ value: JSONValue?, fallback: Double, zero: Bool = false) -> Double {
    let n: Double?
    if let s = value?.stringValue {
        let text = s.trimmingCharacters(in: .whitespacesAndNewlines)
        n = Double(text.hasSuffix("px") ? String(text.dropLast(2)) : text)
    } else { n = value?.doubleValue }
    guard let n, n.isFinite, zero ? n >= 0 : n > 0 else { return fallback }
    return n
}

private func tooltipColor(_ value: JSONValue?) -> String? {
    guard let s = value?.stringValue, s.hasPrefix("#"), [7, 9].contains(s.count),
          s.dropFirst().allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
    return s
}

internal struct TooltipSettings {
    let config: TooltipConfig
    let positioning: TooltipPositioning?
    let arrow: TooltipArrow?
    let radius: Double
    private let configuredDirection: TooltipDirection?
    private let configuredOffset: Double?
    var direction: TooltipDirection { configuredDirection ?? TooltipDirection(rawValue: config.position) ?? .bottom }
    var alignment: TooltipAlignment { positioning?.alignment ?? .center }
    var offset: Double { configuredOffset ?? config.distanceFromAnchor }
    var allowFlip: Bool { positioning?.allowFlip ?? true }
    var arrowWidth: Double { arrow?.width ?? (config.arrowSize * 2).finiteOrDefault(16) }
    var arrowHeight: Double { arrow?.height ?? config.arrowSize }
    // Legacy shared-fixture oracle only; live D2 geometry always targets the visible anchor center.
    var arrowAlignment: TooltipAlignment { arrow?.alignment ?? config.arrowPosition }
    init(variables: Variables) {
        config = variables.tooltipConfig ?? TooltipConfig()
        let rawRadius = variables.frameUI?.container.style?.cornerRadius
        radius = rawRadius.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? 8
        positioning = variables.positioning
        let fields = variables.raw["positioning"]
        configuredDirection = fields?["direction"]?.stringValue.flatMap(TooltipDirection.init(rawValue:))
        let rawOffset = tooltipDimension(fields?["offset"], fallback: -1, zero: true)
        configuredOffset = rawOffset >= 0 ? rawOffset : nil
        // FrameUI requires a container, but arrow parsing must also work independently.
        arrow = variables.frameUI?.arrow ?? variables.raw["frameUI"]?["arrow"].flatMap { raw in
            guard raw.objectValue != nil, let data = try? JSONEncoder().encode(raw) else { return nil }
            return try? JSONDecoder().decode(TooltipArrow.self, from: data)
        }
    }
}

private extension Double {
    func finiteOrDefault(_ fallback: Double) -> Double { isFinite ? self : fallback }
}

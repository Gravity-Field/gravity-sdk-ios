import Foundation

public struct Variables: Decodable {
    public let tooltipConfig: TooltipConfig?
    public let positioning: TooltipPositioning?
    public let frameUI: FrameUI?
    public let elements: [Element]?
    public let onLoad: ContentActionModel?
    public let onImpression: ContentActionModel?
    public let onVisibleImpression: ContentActionModel?
    public let onClose: ContentActionModel?
    /// Raw `variables` object exactly as it arrived from the server, including
    /// keys that have no typed counterpart and null values. Empty for
    /// `Variables` constructed by hand rather than decoded from JSON.
    public let raw: [String: JSONValue]

    enum CodingKeys: String, CodingKey {
        case tooltipConfig, positioning, frameUI, elements, onLoad, onImpression, onVisibleImpression, onClose
    }

    public init(
        frameUI: FrameUI? = nil,
        elements: [Element]? = nil,
        onLoad: ContentActionModel? = nil,
        onImpression: ContentActionModel? = nil,
        onVisibleImpression: ContentActionModel? = nil,
        onClose: ContentActionModel? = nil
    ) {
        self.tooltipConfig = nil
        self.positioning = nil
        self.frameUI = frameUI
        self.elements = elements
        self.onLoad = onLoad
        self.onImpression = onImpression
        self.onVisibleImpression = onVisibleImpression
        self.onClose = onClose
        self.raw = [:]
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try decoder.singleValueContainer().decode([String: JSONValue].self)
        tooltipConfig = (try? container.decode([String: JSONValue].self, forKey: .tooltipConfig)) == nil ? nil : try? container.decode(TooltipConfig.self, forKey: .tooltipConfig)
        positioning = (try? container.decode([String: JSONValue].self, forKey: .positioning)) == nil ? nil : try? container.decode(TooltipPositioning.self, forKey: .positioning)
        // Tolerant tooltip settings must not relax released ordinary-content decoding.
        if container.contains(.tooltipConfig) || container.contains(.positioning) || raw["frameUI"]?["arrow"] != nil {
            do {
                frameUI = try container.decodeIfPresent(FrameUI.self, forKey: .frameUI)
            } catch {
                frameUI = nil
                GravityLogger.i(prefix: "Tooltip", "Warning: invalid tooltip frameUI ignored")
            }
        } else {
            frameUI = try container.decodeIfPresent(FrameUI.self, forKey: .frameUI)
        }
        elements = try container.decodeIfPresent([Element].self, forKey: .elements)
        onLoad = try container.decodeIfPresent(ContentActionModel.self, forKey: .onLoad)
        onImpression = try container.decodeIfPresent(ContentActionModel.self, forKey: .onImpression)
        onVisibleImpression = try container.decodeIfPresent(ContentActionModel.self, forKey: .onVisibleImpression)
        onClose = try container.decodeIfPresent(ContentActionModel.self, forKey: .onClose)
        self.raw = raw
    }

    /// Reads an arbitrary `variables` key, e.g. `variables["my-param"]`.
    public subscript(key: String) -> JSONValue? {
        raw[key]
    }
}

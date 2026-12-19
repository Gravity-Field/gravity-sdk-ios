import Foundation
import SwiftUI

public struct DragHandle: Decodable {
    public let style: Style

    public init(style: Style = Style()) {
        self.style = style
    }

    private enum CodingKeys: String, CodingKey { case style }
    private enum VisibilityKeys: String, CodingKey { case visible }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let visibility = try container.nestedContainer(keyedBy: VisibilityKeys.self, forKey: .style)
        guard (try? visibility.decode(Bool.self, forKey: .visible)) == true else {
            throw DecodingError.dataCorruptedError(forKey: .visible, in: visibility,
                debugDescription: "A drag handle requires style.visible=true")
        }
        style = (try? container.decode(Style.self, forKey: .style)) ?? Style()
    }

    public var color: Color { style.backgroundColor ?? Color(red: 217.0 / 255, green: 217.0 / 255, blue: 217.0 / 255) }
    public var width: Double { dimension(style.size?.width, fallback: 36) }
    public var height: Double { min(dimension(style.size?.height, fallback: 4), 64) }
    public var cornerRadius: Double { dimension(style.cornerRadius, fallback: height / 2) }
    public var margin: GravityMargin {
        guard let margin = style.margin else { return GravityMargin(top: 18, bottom: 4) }
        func safe(_ value: Double) -> Double { value.isFinite ? max(0, value) : 0 }
        return GravityMargin(left: safe(margin.left), right: safe(margin.right),
                             top: min(safe(margin.top), 64), bottom: min(safe(margin.bottom), 64))
    }

    private func dimension(_ value: Double?, fallback: Double) -> Double {
        guard let value, value.isFinite, value > 0 else { return fallback }
        return value
    }
}

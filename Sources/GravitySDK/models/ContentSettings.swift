import Foundation

public struct ContentSettings: Codable, Sendable {
    public let skusOnly: Bool
    public let fields: [String]?
    
    public init(
        skusOnly: Bool = false,
        fields: [String]? = nil
    ) {
        self.skusOnly = skusOnly
        self.fields = fields
    }

    enum CodingKeys: String, CodingKey {
        case skusOnly, fields
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(skusOnly, forKey: .skusOnly)
        try container.encode(fields, forKey: .fields)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        skusOnly = try container.decodeIfPresent(Bool.self, forKey: .skusOnly) ?? false
        fields = try container.decodeIfPresent([String].self, forKey: .fields)
    }
}

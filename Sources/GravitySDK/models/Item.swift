import Foundation

public struct Item: Decodable {
    public let id: String
    public let values: [String: String]

    public init(
        id: String,
        values: [String: String] = [:]
    ) {
        self.id = id
        self.values = values
    }

    enum CodingKeys: String, CodingKey {
        case id, values
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        values = try container.decodeIfPresent([String: String].self, forKey: .values) ?? [:]
    }
    /// Decode one item at a time so a malformed sibling cannot reject a response.
    internal static func decodeList<Key: CodingKey>(from container: KeyedDecodingContainer<Key>, forKey key: Key) -> [Item] {
        // Flutter distinguishes absent/null (handled by the caller) from a
        // present non-list value, which becomes an empty list.
        guard var list = try? container.nestedUnkeyedContainer(forKey: key) else {
            warnMalformedResponseUnit("items list")
            return []
        }
        var valid: [Item] = []
        while !list.isAtEnd {
            do {
                let decoder = try list.superDecoder()
                valid.append(try Item(from: decoder))
            } catch {
                warnMalformedResponseUnit("item")
            }
        }
        return valid
    }

}

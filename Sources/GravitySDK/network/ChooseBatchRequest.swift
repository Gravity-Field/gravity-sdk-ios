import Foundation

internal struct ChooseBatchRequest {
    struct Item: Encodable {
        let selector: String?
        let campaignId: String?
        let option: ContentSettings
        let rules: [RtRule]?
        private enum CodingKeys: String, CodingKey { case selector, campaignId, option, rules }
        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeIfPresent(selector, forKey: .selector)
            try container.encodeIfPresent(campaignId, forKey: .campaignId)
            try container.encode(option, forKey: .option)
            try container.encodeIfPresent(rules, forKey: .rules)
        }
        var identifier: String { selector.map { "sel:\($0)" } ?? "cid:\(campaignId ?? "")" }
    }
    struct Configuration: Encodable {
        let section: String
        let apiKey: String
        var instanceID: UUID? = nil
    }
    struct Context: Encodable {
        let value: PageContext
        private enum CodingKeys: String, CodingKey { case type, data, location, lng, pageNumber, referrer, utm, attributes }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(value.type, forKey: .type)
            try c.encode(value.data, forKey: .data)
            try c.encode(value.location, forKey: .location)
            try c.encode(value.lng, forKey: .lng)
            try c.encode(value.pageNumber, forKey: .pageNumber)
            try c.encode(value.referrer, forKey: .referrer)
            try c.encode(value.utm, forKey: .utm)
            try c.encode(value.attributes, forKey: .attributes)
        }
    }
    struct EnvelopeKey: Encodable {
        let configuration: Configuration
        let ctx: PageContext
        let options: Options
        let user: User
        let isSessionUser: Bool
    }
    struct DedupKey: Encodable {
        let envelope: EnvelopeKey
        let item: Item
        let generation: UInt64
    }
    let item: Item
    let envelope: EnvelopeKey
    let snapshot: SessionManager.Snapshot
    let customUser: User?
    let device: Device

    var groupKey: String { get throws { try Self.canonical(envelope) } }
    var dedupKey: String { get throws { try Self.canonical(DedupKey(envelope: envelope, item: item, generation: snapshot.generation)) } }

    static func canonical<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    /// Stable kth-occurrence waves, with at most one of each typed identifier.
    static func waves(_ items: [Item]) -> [[Int]] {
        var counts = [String: Int]()
        var result = [[Int]]()
        for (index, item) in items.enumerated() {
            let wave = counts[item.identifier, default: 0]
            counts[item.identifier] = wave + 1
            if result.count == wave { result.append([]) }
            result[wave].append(index)
        }
        return result
    }

    static func demultiplex(_ response: ContentResponse, items: [Item]) -> [ContentResponse] {
        guard items.count > 1 else { return items.map { _ in response } }
        return items.map { item in
            let match: Campaign?
            if let selector = item.selector {
                match = response.data.first { $0.selector == selector }
            } else {
                let matches = response.data.filter { campaign in campaign.payload.contains { $0.campaignId == item.campaignId } }
                match = matches.first { $0.selector == nil } ?? matches.first
            }
            return ContentResponse(user: response.user, data: match.map { [$0] } ?? [])
        }
    }
    /// Batch units decode independently so a malformed campaign cannot discard
    /// another request's valid answer. Direct WithDetails parsing stays unchanged.
    static func parseResponse(_ data: Data) throws -> GravityDataResponse<ContentResponse> {
        do {
            let decoder = JSONDecoder()
            let response = try decoder.decode(Response.self, from: data)
            return GravityDataResponse(data: ContentResponse(user: response.user, data: response.campaigns),
                                       json: try decoder.decode(JSONValue.self, from: data))
        } catch { throw NetworkError.decodingError(error) }
    }

    private struct Response: Decodable {
        let user: User?
        let campaigns: [Campaign]
        private enum CodingKeys: String, CodingKey { case user, data }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            user = try container.decodeIfPresent(User.self, forKey: .user)
            if try !container.contains(.data) || container.decodeNil(forKey: .data) {
                campaigns = []
                return
            }
            var array = try container.nestedUnkeyedContainer(forKey: .data)
            var valid: [Campaign] = []
            while !array.isAtEnd {
                let child = try array.superDecoder()
                do { valid.append(try Campaign(from: child)) }
                catch is DecodingError {
                    GravityLogger.i(prefix: "ChooseBatch", "Warning: skipped malformed campaign")
                }
            }
            campaigns = valid
        }
    }

}

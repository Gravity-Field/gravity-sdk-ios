import Foundation

public struct ContentResponse: Decodable {
    public let user: User?
    public let data: [Campaign]

    public init(
        user: User? = nil,
        data: [Campaign] = []
    ) {
        self.user = user
        self.data = data
    }

    enum CodingKeys: String, CodingKey {
        case user, data
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        user = try container.decodeIfPresent(User.self, forKey: .user)
        if !container.contains(.data) {
            data = []
        } else if try container.decodeNil(forKey: .data) {
            data = []
        } else {
            data = try container.decodeValidArray(Campaign.self, forKey: .data, unit: "campaign")
        }
    }
}

extension ContentResponse {
    func campaignLocation(_ campaignId: String,
                          usableRoot: (CampaignContent) -> Bool = { _ in true }) -> (campaign: Int, variation: Int)? {
        let indices = data.indices.sorted {
            if (data[$0].selector == nil) != (data[$1].selector == nil) { return data[$0].selector == nil }
            return $0 < $1
        }
        let matches = indices.flatMap { index in
            data[index].payload.indices.compactMap { variation -> (Int, Int)? in
                data[index].payload[variation].campaignId == campaignId ? (index, variation) : nil
            }
        }
        guard let first = matches.first else { return nil }
        return matches.first { index, variation in
            data[index].payload[variation].contents.contains { $0.step == nil && usableRoot($0) }
        } ?? first
    }

    func prioritizingCampaign(_ campaignId: String,
                             usableRoot: (CampaignContent) -> Bool = { _ in true }) -> ContentResponse {
        // Legacy single answers do not always echo the requested identifier.
        guard let (index, variation) = campaignLocation(campaignId, usableRoot: usableRoot) else { return self }
        var campaigns = data
        let selected = campaigns.remove(at: index).prioritizingVariation(at: variation)
        campaigns.insert(selected, at: 0)
        return ContentResponse(user: user, data: campaigns)
    }
}

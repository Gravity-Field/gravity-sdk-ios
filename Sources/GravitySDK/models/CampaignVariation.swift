import Foundation

public struct CampaignVariation: Decodable {
    public let campaignId: String
    public let experienceId: String
    public let variationId: String
    public let decisionId: String
    public let contents: [CampaignContent]
    
    public init(
        campaignId: String,
        experienceId: String,
        variationId: String,
        decisionId: String,
        contents: [CampaignContent] = []
    ) {
        self.campaignId = campaignId
        self.experienceId = experienceId
        self.variationId = variationId
        self.decisionId = decisionId
        self.contents = contents
    }

    enum CodingKeys: String, CodingKey {
        case campaignId, experienceId, variationId, decisionId, contents
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        campaignId = try container.decode(String.self, forKey: .campaignId)
        experienceId = try container.decode(String.self, forKey: .experienceId)
        variationId = try container.decode(String.self, forKey: .variationId)
        decisionId = try container.decode(String.self, forKey: .decisionId)
        contents = try container.decodeValidArray(CampaignContent.self, forKey: .contents, unit: "content")
    }
}

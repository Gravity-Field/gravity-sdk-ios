import Foundation

public struct Campaign: Decodable {
    public let selector: String?
    public let payload: [CampaignVariation]
    
    public init(
        selector: String? = nil,
        payload: [CampaignVariation] = []
    ) {
        self.selector = selector
        self.payload = payload
    }

    enum CodingKeys: String, CodingKey { case selector, payload }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        selector = try container.decodeIfPresent(String.self, forKey: .selector)
        payload = try container.decodeValidArray(CampaignVariation.self, forKey: .payload, unit: "variation")
    }

}

extension Campaign {
    /// Select the root first; invalid products reject that placement rather than
    /// falling through to a later root, matching Flutter inline selection.
    func firstInlineRootContent() -> CampaignContent? {
        guard let content = payload.lazy.flatMap(\.contents).first(where: { $0.step == nil && $0.placeholderId == nil }),
              content.isValidForInline else { return nil }
        return content
    }

    func firstRootContent() -> CampaignContent? {
        payload.lazy.flatMap(\.contents).first { $0.step == nil }
    }
}

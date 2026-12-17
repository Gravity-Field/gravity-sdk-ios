import Foundation

public struct CampaignContent: Decodable {
    public let contentId: String
    public let templateSystemName: TemplateSystemName?
    public let deliveryMethod: DeliveryMethod
    public let contentType: String
    public let step: Int?
    public let variables: Variables?
    public let products: Products?
    public let items: [Item]?
    public let custom: CustomModel?
    public let events: [Event]?

    public init(
        contentId: String,
        templateSystemName: TemplateSystemName? = nil,
        deliveryMethod: DeliveryMethod,
        contentType: String,
        step: Int?,
        variables: Variables? = nil,
        products: Products? = nil,
        items: [Item]? = nil,
        custom: CustomModel? = nil,
        events: [Event]? = nil
    ) {
        self.contentId = contentId
        self.templateSystemName = templateSystemName
        self.deliveryMethod = deliveryMethod
        self.contentType = contentType
        self.step = step
        self.variables = variables
        self.products = products
        self.items = items
        self.custom = custom
        self.events = events
    }

    enum CodingKeys: String, CodingKey {
        case contentId, templateSystemName, deliveryMethod, contentType, step
        case variables, products, items, custom, events
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        contentId = try container.decode(String.self, forKey: .contentId)
        templateSystemName = try container.decodeIfPresent(TemplateSystemName.self, forKey: .templateSystemName)
        deliveryMethod = try container.decode(DeliveryMethod.self, forKey: .deliveryMethod)
        contentType = try container.decode(String.self, forKey: .contentType)
        step = try container.decodeIfPresent(Int.self, forKey: .step)
        variables = try container.decodeIfPresent(Variables.self, forKey: .variables)
        products = try container.decodeIfPresent(Products.self, forKey: .products)
        custom = try container.decodeIfPresent(CustomModel.self, forKey: .custom)
        if container.contains(.events), try !container.decodeNil(forKey: .events) {
            events = try container.decodeValidArray(Event.self, forKey: .events, unit: "event")
        } else {
            events = nil
        }
        if !container.contains(.items) {
            items = nil
        } else if try container.decodeNil(forKey: .items) {
            items = nil
        } else {
            items = Item.decodeList(from: container, forKey: .items)
        }
    }

    /// Raw `variables` object of this content, including keys with no typed
    /// counterpart in `Variables`. Empty when the content has no variables.
    public var rawVariables: [String: JSONValue] {
        variables?.raw ?? [:]
    }
}

extension Array where Element == CampaignContent {
    func firstByStep() -> CampaignContent? {
        let lowestStep = filter { $0.step != nil }
            .min { ($0.step ?? 0) < ($1.step ?? 0) }
        return lowestStep ?? first
    }

    func firstByStepNullsFirst() -> CampaignContent? {
        min { lhs, rhs in
            switch (lhs.step, rhs.step) {
            case (nil, nil):
                return false
            case (nil, _):
                return true
            case (_, nil):
                return false
            case let (lhsStep?, rhsStep?):
                return lhsStep < rhsStep
            }
        }
    }
}

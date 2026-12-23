import Foundation

public struct CampaignContent: Decodable {
    internal var inlineVisibleImpression: InlineVisibleImpression?
    public let contentId: String
    public let templateSystemName: TemplateSystemName?
    public let deliveryMethod: DeliveryMethod
    public let contentType: String
    public let step: Int?
    internal var placeholderId: String?
    /// An empty delivery method and no placeholder: a control group without a chosen type.
    internal var hasNoType = false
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
        self.placeholderId = nil
        self.variables = variables
        self.products = products
        self.items = items
        self.custom = custom
        self.events = events
    }

    enum CodingKeys: String, CodingKey {
        case contentId, templateSystemName, deliveryMethod, contentType, step, placeholderId
        case variables, products, items, custom, events
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        contentId = try container.decode(String.self, forKey: .contentId)
        templateSystemName = try container.decodeIfPresent(TemplateSystemName.self, forKey: .templateSystemName)
        deliveryMethod = try container.decode(DeliveryMethod.self, forKey: .deliveryMethod)
        contentType = try container.decode(String.self, forKey: .contentType)
        step = try container.decodeResponseIntegerIfPresent(forKey: .step)
        placeholderId = (try? container.decodeIfPresent(String.self, forKey: .placeholderId)) ?? nil
        hasNoType = (try? container.decode(String.self, forKey: .deliveryMethod)) == ""
            && (try? container.decodeNil(forKey: .placeholderId)) != false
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

    internal var isValidForInline: Bool {
        products == nil || products?.slots?.isEmpty == false
    }

    internal var hasRenderableElements: Bool {
        let elements = variables?.elements ?? []
        if elements.contains(where: { element in
            switch element.type {
            case .unknown: return false
            case .productsContainer: return products?.slots?.isEmpty == false
            default: return true
            }
        }) { return true }
        guard [.modal, .bottomSheet, .fullScreen].contains(deliveryMethod),
              let background = variables?.frameUI?.container.style?.backgroundImage,
              !background.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let padding = variables?.frameUI?.container.style?.padding
        return deliveryMethod == .fullScreen || !elements.isEmpty || (padding?.top ?? 0) + (padding?.bottom ?? 0) > 0
    }

    internal func canRenderInApp(anchored: Bool = false) -> Bool {
        guard hasRenderableElements else { return false }
        switch deliveryMethod {
        case .modal, .bottomSheet, .fullScreen: return true
        case .snackBar: return templateSystemName != nil && templateSystemName != .unknown && variables?.frameUI != nil
        case .tooltip: return anchored
        case .inline, .unknown: return false
        }
    }

    /// Raw `variables` object of this content, including keys with no typed
    /// counterpart in `Variables`. Empty when the content has no variables.
    public var rawVariables: [String: JSONValue] {
        variables?.raw ?? [:]
    }
}

extension CampaignVariation {
    /// The server sent an in-app without content on purpose, e.g. for a control group.
    /// Damaged content and content that the app may draw itself do not count.
    internal func isEmptyOnPurpose(selector: String?) -> Bool {
        guard contents.count == 1, !hasDroppedContents, let content = contents.first, content.step == nil,
              content.products == nil, content.items == nil,
              content.events?.first(where: { $0.type == .visibleImpression })?.urls
                  .contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) == true else { return false }
        let isInApp = [.modal, .bottomSheet, .fullScreen, .snackBar].contains(content.deliveryMethod)
        guard let variables = content.variables else {
            // The server drops empty variables and keeps their text in `custom`.
            // A selector or a placeholder means an inline campaign.
            return (isInApp || (content.hasNoType && selector == nil))
                && ["", "{}"].contains((content.custom?.json ?? "").filter { !$0.isWhitespace })
        }
        guard isInApp, variables.elements?.isEmpty != false,
              variables.raw.keys.allSatisfy({ Variables.CodingKeys(stringValue: $0) != nil }),
              // A frame of a wrong type may be dropped at decoding.
              (variables.raw["frameUI"] ?? .null) == .null || variables.frameUI != nil else { return false }
        // The typed style drops an image of a wrong type.
        let image = variables.raw["frameUI"]?["container"]?["style"]?["backgroundImage"] ?? .null
        return image == .null || image.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true
    }
}

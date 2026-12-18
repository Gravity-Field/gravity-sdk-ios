import Foundation

public struct Element: Decodable {
    public let type: ElementType
    public let text: String?
    public let src: String?
    public let onClick: OnClickModel?
    public let itemCard: ItemCard?
    public let style: Style
    internal let ratingStyle: FormRatingStyle
    internal let formInput: FormInput?
    internal let visibleWhen: FormCondition?
    
    public init(
        type: ElementType,
        text: String? = nil,
        src: String? = nil,
        onClick: OnClickModel? = nil,
        itemCard: ItemCard? = nil,
        style: Style = Style.empty
    ) {
        self.type = type
        self.text = text
        self.src = src
        self.onClick = onClick
        self.itemCard = itemCard
        self.style = style
        self.ratingStyle = FormRatingStyle()
        self.formInput = nil
        self.visibleWhen = nil
    }

    enum CodingKeys: String, CodingKey {
        case type, text, src, onClick, itemCard, style, visibleWhen
    }

    public init(from decoder: Decoder) throws {
        guard let c = try? decoder.container(keyedBy: CodingKeys.self) else {
            self = Element(type: .unknown("malformed")); return
        }
        let rawType = (try? c.decode(String.self, forKey: .type)) ?? "malformed"
        let candidate = ElementType.fromString(rawType)
        var parsedInput: FormInput?
        var condition: FormCondition?
        var valid = rawType != "malformed"
        do {
            if candidate == .textInput || candidate == .optionSelect { parsedInput = try FormInput(from: decoder) }
            if c.contains(.visibleWhen) { condition = try c.decode(FormCondition.self, forKey: .visibleWhen) }
        } catch { valid = false }
        type = valid ? candidate : .unknown(rawType)
        text = try? c.decodeIfPresent(String.self, forKey: .text)
        src = try? c.decodeIfPresent(String.self, forKey: .src)
        onClick = try? c.decodeIfPresent(OnClickModel.self, forKey: .onClick)
        itemCard = try? c.decodeIfPresent(ItemCard.self, forKey: .itemCard)
        style = valid ? ((try? c.decode(Style.self, forKey: .style)) ?? .empty) : .empty
        ratingStyle = (try? c.decode(FormStyleProjection.self, forKey: .style))?.rating ?? FormRatingStyle()
        formInput = valid ? parsedInput : nil
        visibleWhen = valid ? condition : nil
        if !valid { GravityLogger.i(prefix: "Form", "Malformed element demoted") }
    }

}

public enum ElementType: Decodable, Equatable {
    case image
    case text
    case webview
    case button
    case spacer
    case productsContainer
    case itemsContainer
    case textInput
    case optionSelect
    case unknown(String)
    
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(String.self)
        self = ElementType.fromString(rawValue)
    }
    
    public static func fromString(_ type: String) -> ElementType {
        switch type {
        case "textInput", "text-input", "text_input": return .textInput
        case "optionSelect", "option-select", "option_select": return .optionSelect
        case "image": return .image
        case "text": return .text
        case "webview": return .webview
        case "button": return .button
        case "spacer": return .spacer
        case "productsContainer", "products-container", "products_container": return .productsContainer
        case "itemsContainer", "items-container", "items_container": return .itemsContainer
        default: return .unknown(type)
        }
    }
}

public struct OnClickModel: Decodable {
    public let action: Action
    public let copyData: String?
    public let step: Int?
    public let itemId: String?
    public let url: String?
    public let type: FollowUrlType?
    public let deeplink: String?
    public let closeOnClick: Bool
    internal let formAction: FormAction?
    
    public init(
        action: Action,
        copyData: String? = nil,
        step: Int? = nil,
        itemId: String? = nil,
        url: String? = nil,
        type: FollowUrlType? = nil,
        deeplink: String? = nil,
        closeOnClick: Bool = true
    ) {
        self.action = action
        self.copyData = copyData
        self.step = step
        self.itemId = itemId
        self.url = url
        self.type = type
        self.deeplink = deeplink
        self.closeOnClick = closeOnClick
        self.formAction = nil
    }

    enum CodingKeys: String, CodingKey {
        case action, copyData, step, itemId, url, type, deeplink, closeOnClick
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let candidate = try c.decode(Action.self, forKey: .action)
        if candidate == .submitForm {
            copyData = nil; step = nil; itemId = nil; url = nil; type = nil; deeplink = nil
            do {
                let parsed = try FormAction(from: decoder)
                closeOnClick = c.contains(.closeOnClick) ? try c.decode(Bool.self, forKey: .closeOnClick) : true
                formAction = parsed
                action = .submitForm
            } catch {
                action = .unknown("submit_form"); closeOnClick = false; formAction = nil
                GravityLogger.i(prefix: "Form", "Malformed submit action demoted")
            }
        } else {
            action = candidate
            copyData = try c.decodeIfPresent(String.self, forKey: .copyData)
            step = try c.decodeResponseIntegerIfPresent(forKey: .step)
            itemId = try c.decodeIfPresent(String.self, forKey: .itemId)
            url = try c.decodeIfPresent(String.self, forKey: .url)
            type = try c.decodeIfPresent(FollowUrlType.self, forKey: .type) ?? .browser
            deeplink = try c.decodeIfPresent(String.self, forKey: .deeplink)
            closeOnClick = try c.decodeIfPresent(Bool.self, forKey: .closeOnClick) ?? true
            formAction = nil
        }
    }

    private init(copy: OnClickModel, itemId: String?) {
        action = copy.action; copyData = copy.copyData; step = copy.step
        self.itemId = itemId; url = copy.url; type = copy.type; deeplink = copy.deeplink
        closeOnClick = copy.closeOnClick; formAction = copy.formAction
    }
    public func copyWith(itemId: String?) -> OnClickModel { OnClickModel(copy: self, itemId: itemId) }

}

public enum FollowUrlType: Decodable, Equatable {
    case browser
    case webview
    
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(String.self)
        self = FollowUrlType.fromString(rawValue)
    }
    
    public static func fromString(_ type: String) -> FollowUrlType {
        switch type {
        case "browser": return .browser
        case "webview": return .webview
        default: return .browser
        }
    }
}

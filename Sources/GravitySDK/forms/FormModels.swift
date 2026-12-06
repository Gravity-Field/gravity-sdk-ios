import Foundation

internal enum FormParseError: Error { case malformed }

indirect enum FormCondition: Decodable {
    case all([FormCondition])
    case any([FormCondition])
    case leaf(attributeName: String, operation: String, value: JSONValue?)
    private enum Keys: String, CodingKey { case all, any, attributeName, `operator`, value }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        if c.contains(.all) || c.contains(.any) {
            guard c.contains(.all) != c.contains(.any), !c.contains(.attributeName), !c.contains(.operator) else {
                throw FormParseError.malformed
            }
            let key: Keys = c.contains(.all) ? .all : .any
            let children = try c.decode([FormCondition].self, forKey: key)
            guard !children.isEmpty else { throw FormParseError.malformed }
            self = key == .all ? .all(children) : .any(children)
        } else {
            let name = try c.decode(String.self, forKey: .attributeName)
            let op = try c.decode(String.self, forKey: .operator)
            guard !name.isEmpty else { throw FormParseError.malformed }
            if ["is_empty", "is_not_empty"].contains(op) {
                self = .leaf(attributeName: name, operation: op, value: nil)
            } else {
                guard ["equal", "not_equal", "less", "less_or_equal", "more", "more_or_equal"].contains(op) else {
                    throw FormParseError.malformed
                }
                let value = try c.decode(JSONValue.self, forKey: .value)
                guard value.stringValue != nil || value.formNumber != nil else { throw FormParseError.malformed }
                self = .leaf(attributeName: name, operation: op, value: value)
            }
        }
    }

    func evaluate(_ state: [String: JSONValue]) -> Bool {
        switch self {
        case .all(let children): return children.allSatisfy { $0.evaluate(state) }
        case .any(let children): return children.contains { $0.evaluate(state) }
        case .leaf(let name, let op, let rhs):
            let lhs = state[name] ?? .null
            let equal: Bool
            if let a = lhs.formNumber, let b = rhs?.formNumber {
                equal = a == b
            } else if let a = lhs.stringValue, let b = rhs?.stringValue {
                equal = a == b
            } else {
                equal = false
            }
            switch op {
            case "equal": return equal
            case "not_equal": return !equal
            case "is_empty": return lhs == .null || lhs.stringValue.map { FormInput.trim($0).isEmpty } == true
            case "is_not_empty": return !(lhs == .null || lhs.stringValue.map { FormInput.trim($0).isEmpty } == true)
            default:
                guard let a = lhs.formNumber, let b = rhs?.formNumber else { return false }
                switch op {
                case "less": return a < b
                case "less_or_equal": return a <= b
                case "more": return a > b
                case "more_or_equal": return a >= b
                default: return false
                }
            }
        }
    }
}

extension JSONValue {
    var formNumber: Decimal? {
        switch self {
        case .integer(let n): return Decimal(n)
        case .number(let n):
            return n.isFinite ? Decimal(string: String(n), locale: Locale(identifier: "en_US_POSIX")) : nil
        default: return nil
        }
    }
    var formString: String {
        switch self {
        case .string(let s): return s
        case .null: return ""
        case .integer(let n): return String(n)
        case .number(let n):
            guard n.isFinite else { return "" }
            if let integral = Int64(exactly: n) { return String(integral) }
            return String(n)
        case .bool(let b): return String(b)
        default: return ""
        }
    }
}

struct FormEffect: Decodable {
    enum Kind: String {
        case none, close
        case openURL = "open_url"
        case openDeeplink = "open_deeplink"
        case openStep = "open_step"
    }
    let kind: Kind
    let url: String?
    let urlType: FollowUrlType
    let deeplink: String?
    let step: Int?
    private enum Keys: String, CodingKey { case effect, url, type, deeplink, step }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let raw = try c.decode(String.self, forKey: .effect)
        guard let kind = Kind(rawValue: raw == "follow_url" ? "open_url" : raw) else { throw FormParseError.malformed }
        self.kind = kind
        url = kind == .openURL ? try c.decode(String.self, forKey: .url) : nil
        deeplink = kind == .openDeeplink ? try c.decode(String.self, forKey: .deeplink) : nil
        step = kind == .openStep ? try FormDecoding.integer(c, .step, decoder) : nil
        if url?.isEmpty == true || deeplink?.isEmpty == true { throw FormParseError.malformed }
        urlType = kind == .openURL && (try? c.decode(String.self, forKey: .type)) == "webview" ? .webview : .browser
    }
}

struct FormRoute: Decodable {
    let condition: FormCondition?
    let effects: [FormEffect]
    private enum Keys: String, CodingKey { case when, `do` }
    init(from decoder: Decoder) throws { try self.init(from: decoder, requireWhen: true) }
    init(from decoder: Decoder, requireWhen: Bool) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        condition = requireWhen ? try c.decode(FormCondition.self, forKey: .when) : nil
        effects = try c.decode([FormEffect].self, forKey: .do)
        guard !effects.isEmpty, !effects.dropLast().contains(where: { $0.kind == .openStep }) else {
            throw FormParseError.malformed
        }
    }
}

struct FormAction: Decodable {
    struct EventSpec: Decodable {
        let type: String
        let name: String
    }
    let event: EventSpec
    let defaultRoute: FormRoute
    let routes: [FormRoute]
    private enum Keys: String, CodingKey { case event, `default`, routes }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        event = try c.decode(EventSpec.self, forKey: .event)
        guard !event.type.isEmpty, !event.name.isEmpty else { throw FormParseError.malformed }
        defaultRoute = try FormRoute(from: c.superDecoder(forKey: .default), requireWhen: false)
        routes = c.contains(.routes) ? try c.decode([FormRoute].self, forKey: .routes) : []
        guard routes.allSatisfy({ $0.condition != nil }) else { throw FormParseError.malformed }
    }
    func effects(for snapshot: [String: JSONValue]) -> [FormEffect] {
        routes.first(where: { $0.condition?.evaluate(snapshot) == true })?.effects ?? defaultRoute.effects
    }
}

struct FormInput: Decodable {
    struct RatingOption: Decodable {
        let value: Int
        let onClick: OnClickModel?
        private enum Keys: String, CodingKey { case value, onClick }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            value = try FormDecoding.integer(c, .value, decoder)
            let click = try? c.decode(OnClickModel.self, forKey: .onClick)
            onClick = click?.action == .submitForm ? click : nil
        }
    }
    let attributeName: String
    let required: Bool
    let placeholder: String?
    let minLength: Int?
    let maxLength: Int?
    let showCounter: Bool
    let options: [RatingOption]?
    private enum Keys: String, CodingKey {
        case attributeName, required, placeholder, minLength, maxLength, showCounter, options, type, displayFormat,
            selectMode
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        attributeName = try c.decode(String.self, forKey: .attributeName)
        guard !attributeName.isEmpty, attributeName != "submitted" else { throw FormParseError.malformed }
        required = c.contains(.required) ? try c.decode(Bool.self, forKey: .required) : false
        placeholder = c.contains(.placeholder) ? try c.decode(String.self, forKey: .placeholder) : nil
        showCounter = c.contains(.showCounter) ? try c.decode(Bool.self, forKey: .showCounter) : true
        let min = c.contains(.minLength) ? try FormDecoding.integer(c, .minLength, decoder) : nil
        maxLength = c.contains(.maxLength) ? try FormDecoding.integer(c, .maxLength, decoder) : nil
        guard min.map({ $0 >= 0 }) ?? true, maxLength.map({ $0 > 0 }) ?? true,
            min == nil || maxLength == nil || min! <= maxLength!
        else { throw FormParseError.malformed }
        minLength = min == 0 ? nil : min
        let type = try c.decode(String.self, forKey: .type)
        if ElementType.fromString(type) == .optionSelect {
            guard try c.decode(String.self, forKey: .displayFormat) == "rating" else { throw FormParseError.malformed }
            if c.contains(.selectMode), try c.decode(String.self, forKey: .selectMode) != "single" {
                throw FormParseError.malformed
            }
            let values = try c.decode([RatingOption].self, forKey: .options)
            guard values.map(\.value) == [1, 2, 3, 4, 5] else { throw FormParseError.malformed }
            options = values
        } else {
            options = nil
        }
    }
    func isValid(_ value: JSONValue?) -> Bool {
        let value = value ?? .null
        let empty = value == .null || value.stringValue.map { Self.trim($0).isEmpty } == true
        if (required || (minLength ?? 0) > 0) && empty { return false }
        if let minLength, let text = value.stringValue { return Self.trim(text).count >= minLength }
        return true
    }
    func limited(_ text: String) -> String { maxLength.map { String(text.prefix($0)) } ?? text }
    var minimumHint: String? {
        guard let n = minLength else { return nil }
        let last = n % 10
        let hundred = n % 100
        let word =
            last == 1 && hundred != 11
            ? "символ" : ((2...4).contains(last) && !(12...14).contains(hundred) ? "символа" : "символов")
        return "Минимум \(n) \(word)"
    }
    static func trim(_ value: String) -> String {
        let scalars: [Unicode.Scalar] = Array(value.unicodeScalars)
        func whitespace(_ s: Unicode.Scalar) -> Bool {
            let n = s.value
            return (9...13).contains(n)
                || [0x20, 0x85, 0xa0, 0x1680, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff].contains(n)
                || (0x2000...0x200a).contains(n)
        }
        var start = 0
        var end = scalars.count
        while start < end && whitespace(scalars[start]) { start += 1 }
        while end > start && whitespace(scalars[end - 1]) { end -= 1 }
        return String(String.UnicodeScalarView(scalars[start..<end]))
    }
}

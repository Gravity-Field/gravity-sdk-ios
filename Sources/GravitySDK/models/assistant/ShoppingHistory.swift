import Foundation

/// Response of `POST /shopping/history`; messages go from old to new.
internal struct ShoppingHistory {
    let items: [ShoppingHistoryItem]

    /// Returns nil without an `items` array; messages without text and answers without a response are skipped.
    static func fromJson(_ json: JSONValue) -> ShoppingHistory? {
        guard let items = json["items"]?.arrayValue else { return nil }
        let messageFormat = json["messageFormat"]
        return ShoppingHistory(items: items.compactMap { ShoppingHistoryItem.fromJson($0, messageFormat: messageFormat) })
    }
}

internal enum ShoppingHistoryItem {

    case question(id: String?, text: String)

    /// `response` carries the answer id as its assistantMessageId; `reaction` is the saved rating, if any.
    case answer(response: ShoppingGenerateResponse, reaction: String?)

    static func fromJson(_ json: JSONValue, messageFormat: JSONValue?) -> ShoppingHistoryItem? {
        let id = json["id"]?.stringValue?.nonBlank
        switch json["role"]?.stringValue {
        case "user":
            return questionText(json["content"]).map { .question(id: id, text: $0) }

        case "assistant":
            guard let response = json["response"], response.objectValue != nil else { return nil }
            var wrapped: [String: JSONValue] = ["response": response]
            if let messageFormat { wrapped["messageFormat"] = messageFormat }
            if let id { wrapped["assistantMessageId"] = .string(id) }
            if let events = json["events"] { wrapped["events"] = events }
            return .answer(
                response: ShoppingGenerateResponse.fromJson(.object(wrapped)),
                reaction: json["feedback"]?["reaction"]?.stringValue
            )

        default:
            return nil
        }
    }

    /// A string, or the text parts of a content array joined by line breaks.
    private static func questionText(_ content: JSONValue?) -> String? {
        let text: String?
        switch content {
        case let .string(value):
            text = value
        case let .array(parts):
            text = parts.compactMap { part -> String? in
                if let value = part.stringValue { return value }
                guard part.objectValue != nil else { return nil }
                let type = part["type"]
                guard type == nil || type?.isNull == true || type?.stringValue == "text" else { return nil }
                return part["text"]?.stringValue
            }.joined(separator: "\n")
        default:
            text = nil
        }
        return text?.nonBlank
    }
}

import Foundation

/// Page of `GET /shopping/dialogs`.
internal struct ShoppingDialogsPage: Equatable {
    let items: [ShoppingDialog]
    /// Cursor of the next page; nil when there are no more pages.
    let nextCursor: String?

    /// Returns nil without an `items` array; rows without a threadId are skipped.
    static func fromJson(_ json: JSONValue) -> ShoppingDialogsPage? {
        guard let items = json["items"]?.arrayValue else { return nil }
        let pagination = json["pagination"]
        let hasMore = pagination?["hasMore"]?.boolValue == true
        let cursor = pagination?["nextCursor"]?.stringValue

        return ShoppingDialogsPage(
            items: items.compactMap(ShoppingDialog.fromJson),
            nextCursor: hasMore && cursor?.isEmpty == false ? cursor : nil
        )
    }
}

internal struct ShoppingDialog: Equatable, Identifiable {
    let threadId: String
    let title: String?
    /// Time of the last message, or of the creation if there are no messages.
    let updatedAt: Date?

    var id: String { threadId }

    static func fromJson(_ json: JSONValue) -> ShoppingDialog? {
        guard let threadId = json["threadId"]?.stringValue?.nonBlank else { return nil }
        return ShoppingDialog(
            threadId: threadId,
            title: json["title"]?.stringValue?.nonBlank,
            updatedAt: parseIsoDate(json["lastMessageAt"]?.stringValue)
                ?? parseIsoDate(json["createdAt"]?.stringValue)
        )
    }
}

private let isoDateTime = try! NSRegularExpression(
    pattern: #"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(\.\d+)?(Z|[+-]\d{2}:?\d{2})$"#
)

private let isoSecondsFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZ"
    formatter.isLenient = false
    return formatter
}()

/// Parses an ISO 8601 date-time with seconds and a zone offset; fractions are kept to milliseconds.
internal func parseIsoDate(_ raw: String?) -> Date? {
    guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
    let range = NSRange(text.startIndex..., in: text)
    guard let match = isoDateTime.firstMatch(in: text, range: range),
          let dateTime = Range(match.range(at: 1), in: text).map({ String(text[$0]) }),
          let offset = Range(match.range(at: 3), in: text).map({ String(text[$0]) })
    else { return nil }

    let zone = offset == "Z" ? "+0000" : offset.replacingOccurrences(of: ":", with: "")
    guard let seconds = isoSecondsFormatter.date(from: dateTime + zone) else { return nil }

    let fraction = Range(match.range(at: 2), in: text).map { String(text[$0].dropFirst()) } ?? ""
    let millis = fraction.isEmpty ? 0 : Int(String(fraction.prefix(3)).padding(toLength: 3, withPad: "0", startingAt: 0)) ?? 0
    return seconds.addingTimeInterval(Double(millis) / 1000)
}

import Foundation

internal enum InlineListOrdering {
    static func sorted<Card>(_ cards: [Card], variables: (Card) -> Variables?) -> [Card] {
        let ranked = cards.enumerated().map { position, card in
            (position: position, card: card, index: normalizedIndex(variables(card)?.raw["index"]))
        }
        return ranked.sorted { left, right in
            left.index == right.index ? left.position < right.position : left.index < right.index
        }.map { $0.card }
    }

    private static func normalizedIndex(_ value: JSONValue?) -> Int64 {
        guard let value, value != .null else { return 0 }
        switch value {
        case .integer(let number): return number
        case .number(let number) where number.isFinite:
            // Dart num.toInt() truncates fractions and clamps to VM integer bounds.
            if number >= Double(Int64.max) { return .max }
            if number <= Double(Int64.min) { return .min }
            return Int64(number.rounded(.towardZero))
        default: return 0
        }
    }
}

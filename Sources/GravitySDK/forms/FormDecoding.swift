import Foundation

/// JSONDecoder accepts 1.0 as Int. Preserve token provenance at the SDK wire
/// boundary before decoding the strict integer fields used by forms.
internal enum FormDecoding {
    private static let key = CodingUserInfoKey(rawValue: "gravity.form.nonIntegerPaths")!
    static func decoder(for data: Data) throws -> JSONDecoder {
        _ = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        var scanner = NumberScanner(bytes: Array(data))
        try scanner.value(path: [])
        let decoder = JSONDecoder()
        decoder.userInfo[key] = scanner.nonIntegers
        return decoder
    }
    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try decoder(for: data).decode(type, from: data)
    }
    static func integer<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ field: K, _ decoder: Decoder) throws -> Int {
        let path = (decoder.codingPath + [field]).map { $0.intValue.map(String.init) ?? $0.stringValue }
        guard !(decoder.userInfo[key] as? Set<[String]> ?? []).contains(path) else { throw FormParseError.malformed }
        return try c.decode(Int.self, forKey: field)
    }
    private struct NumberScanner {
        let bytes: [UInt8]
        var index = 0
        var nonIntegers = Set<[String]>()
        mutating func whitespace() {
            while index < bytes.count && [9, 10, 13, 32].contains(bytes[index]) { index += 1 }
        }
        mutating func string() throws -> String {
            let start = index
            index += 1
            while index < bytes.count {
                if bytes[index] == 92 {
                    index += 2
                } else if bytes[index] == 34 {
                    index += 1
                    break
                } else {
                    index += 1
                }
            }
            return try JSONSerialization.jsonObject(with: Data(bytes[start..<index]), options: [.fragmentsAllowed])
                as! String
        }
        mutating func value(path: [String]) throws {
            whitespace()
            guard index < bytes.count else { throw FormParseError.malformed }
            switch bytes[index] {
            case 123:
                index += 1
                whitespace()
                if bytes[index] == 125 {
                    index += 1
                    return
                }
                while true {
                    let name = try string()
                    whitespace()
                    index += 1
                    try value(path: path + [name])
                    whitespace()
                    let end = bytes[index] == 125
                    index += 1
                    if end { break }
                    whitespace()
                }
            case 91:
                index += 1
                whitespace()
                if bytes[index] == 93 {
                    index += 1
                    return
                }
                var position = 0
                while true {
                    try value(path: path + [String(position)])
                    position += 1
                    whitespace()
                    let end = bytes[index] == 93
                    index += 1
                    if end { break }
                }
            case 34: _ = try string()
            default:
                let start = index
                while index < bytes.count && ![9, 10, 13, 32, 44, 93, 125].contains(bytes[index]) { index += 1 }
                let token = bytes[start..<index]
                if token.contains(46) || token.contains(101) || token.contains(69) { nonIntegers.insert(path) }
            }
        }
    }
}

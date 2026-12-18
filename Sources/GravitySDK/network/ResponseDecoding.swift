import Foundation

extension KeyedDecodingContainer {
    /// Response numbers follow Flutter's num.toInt(): truncate toward zero.
    /// Normalize Foundation numeric failures so only the malformed entry is skipped.
    func decodeResponseInteger(forKey key: Key) throws -> Int {
        if let integer = try? decode(Int.self, forKey: key) { return integer }
        if let number = try? decode(Double.self, forKey: key),
           number.isFinite, let integer = Int(exactly: number.rounded(.towardZero)) {
            return integer
        }
        throw DecodingError.dataCorruptedError(forKey: key, in: self,
            debugDescription: "Expected a number representable as an integer")
    }

    func decodeResponseIntegerIfPresent(forKey key: Key) throws -> Int? {
        guard contains(key), try !decodeNil(forKey: key) else { return nil }
        return try decodeResponseInteger(forKey: key)
    }

    /// Each child owns its decoding failure; the enclosing response remains usable.
    func decodeValidArray<Value: Decodable>(
        _ type: Value.Type, forKey key: Key, unit: String
    ) throws -> [Value] {
        var values = try nestedUnkeyedContainer(forKey: key)
        var decoded: [Value] = []
        while !values.isAtEnd {
            let child = try values.superDecoder()
            do { decoded.append(try Value(from: child)) }
            catch is DecodingError { warnMalformedResponseUnit(unit) }
        }
        return decoded
    }
}

func warnMalformedResponseUnit(_ unit: String) {
    // iOS exposes info/error levels, so keep warnings local at info level.
    // Static unit names avoid logging payload values or sending remote reports.
    GravityLogger.i(prefix: "Parsing", "Warning: skipped malformed \(unit)")
}

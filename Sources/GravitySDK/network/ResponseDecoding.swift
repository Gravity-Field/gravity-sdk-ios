import Foundation

extension KeyedDecodingContainer {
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

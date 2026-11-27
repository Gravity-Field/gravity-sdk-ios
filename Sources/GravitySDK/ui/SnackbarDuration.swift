import Foundation

extension CampaignContent {
    /// Numbers truncate toward zero, with a bounded Dispatch conversion.
    /// Invalid values keep the content visible for the four-second default.
    var snackbarDuration: TimeInterval {
        guard let params = variables?.raw["frameUI"]?["params"], !params.isNull else { return 4 }
        guard let fields = params.objectValue else { return invalidSnackbarDuration(params, field: "params") }
        guard let duration = fields["duration"], !duration.isNull else { return 4 }
        guard let value = duration.doubleValue, value.isFinite,
              value.rounded(.towardZero) > 0 else { return invalidSnackbarDuration(duration) }
        return min(value.rounded(.towardZero), Double(Int64.max / 1_000_000_000))
    }

    private func invalidSnackbarDuration(_ value: JSONValue, field: String = "duration") -> TimeInterval {
        let type: String
        switch value {
        case .string: type = "string"
        case .integer, .number: type = "number"
        case .bool: type = "boolean"
        case .array: type = "array"
        case .object: type = "object"
        case .null: type = "null"
        }
        GravityLogger.e("Snackbar", "Invalid snackbar \(field) (\(type)) for content \(contentId); using 4 s")
        return 4
    }
}

import Foundation

extension String {
    /// The string itself, or nil if it is empty or consists of whitespace only.
    var nonBlank: String? {
        trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self
    }
}

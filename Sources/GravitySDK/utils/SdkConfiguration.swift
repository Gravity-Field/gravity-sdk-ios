import Foundation

internal struct SdkConfigurationSnapshot: Sendable {
    var options = Options()
    var contentSettings = ContentSettings()
    var proxyUrl: String?
    var errorReportingEnabled = true
}

/// Process-wide settings, also shared by references saved before `initialize`.
internal final class SdkConfiguration: @unchecked Sendable {
    static let shared = SdkConfiguration()
    private let lock = NSLock()
    private var value = SdkConfigurationSnapshot()

    var snapshot: SdkConfigurationSnapshot {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    @discardableResult
    func update(_ transform: (inout SdkConfigurationSnapshot) -> Void) -> SdkConfigurationSnapshot {
        lock.lock(); defer { lock.unlock() }
        transform(&value)
        return value
    }
}

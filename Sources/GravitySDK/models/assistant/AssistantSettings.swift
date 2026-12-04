import Foundation
import UIKit

/// Assistant configuration. `selector` and `access` are required; everything else is off by default.
public struct AssistantSettings {
    /// Selector of the assistant campaign; the SDK prepares the assistant with it on every tracked view.
    public let selector: String
    public let access: AssistantAccess
    public let resume: AssistantResume
    /// Shows the list of earlier dialogs in the chat header; available only with guest access.
    public let dialogsListEnabled: Bool
    /// Shows the copy action on answers with text.
    public let copyEnabled: Bool
    public let trafficType: AssistantTrafficType
    /// Image of the assistant; the built-in avatar if nil.
    public let image: AssistantImage?

    public init(
        selector: String,
        access: AssistantAccess,
        resume: AssistantResume = AssistantResume(),
        dialogsListEnabled: Bool = false,
        copyEnabled: Bool = false,
        trafficType: AssistantTrafficType = .real,
        image: AssistantImage? = nil
    ) {
        self.selector = selector
        self.access = access
        self.resume = resume
        self.dialogsListEnabled = dialogsListEnabled
        self.copyEnabled = copyEnabled
        self.trafficType = trafficType
        self.image = image
    }
}

/// Image of the assistant. On the start screen it fills `width` × `height` points, keeping its
/// proportions and cropping what does not fit; next to answers it is cropped to a circle.
public struct AssistantImage {
    public let image: UIImage
    public let width: CGFloat
    public let height: CGFloat

    public init(image: UIImage, width: CGFloat = 88, height: CGFloat = 88) {
        self.image = image
        self.width = width
        self.height = height
    }
}

/// Restores the last dialog on the first opening after a restart. The dialog is kept for
/// `ttlMillis` after its last answer; `messageLimit` last messages are loaded, from 1 to 100.
/// With values out of range the assistant is not prepared.
public struct AssistantResume: Equatable {
    public let enabled: Bool
    public let ttlMillis: Int64
    public let messageLimit: Int

    public init(enabled: Bool = false, ttlMillis: Int64 = 24 * 60 * 60 * 1000, messageLimit: Int = 50) {
        self.enabled = enabled
        self.ttlMillis = ttlMillis
        self.messageLimit = messageLimit
    }

    /// Why the values are invalid, or nil if they are valid.
    internal var validationError: String? {
        if ttlMillis <= 0 { return "resume.ttlMillis must be positive" }
        if !(1...100).contains(messageLimit) { return "resume.messageLimit must be in 1...100" }
        return nil
    }
}

/// How the SDK authorizes Shopping API requests.
public enum AssistantAccess: Equatable {

    /// Guest session registered by the SDK for the current section and user.
    case guest

    /// Token issued by the app. Two values are equal when they share the same provider instance.
    case client(AssistantTokenProvider)

    public static func == (lhs: AssistantAccess, rhs: AssistantAccess) -> Bool {
        switch (lhs, rhs) {
        case (.guest, .guest): return true
        case let (.client(left), .client(right)): return left === right
        default: return false
        }
    }
}

public protocol AssistantTokenProvider: AnyObject {
    /// Returns a non-empty access token without the `Bearer` prefix. `forceRefresh` is true
    /// after the Shopping API rejected the previous token. Throw `URLError` for transport
    /// failures; any other error is treated as denied access.
    func getAccessToken(forceRefresh: Bool) async throws -> String
}

public enum AssistantTrafficType: Equatable {
    case real

    /// Requests from test integrations, excluded from production statistics.
    case test
}

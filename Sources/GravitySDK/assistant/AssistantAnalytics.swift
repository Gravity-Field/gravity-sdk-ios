import Foundation

/// Chat lifecycle events, sent by the SDK only. Raw values are part of the public analytics
/// contract; events `withTimestamp` carry the time they happened.
internal enum AssistantLifecycleEvent: String {

    case dialogOpen = "chat_dialog_open"

    /// A question is sent. Automatic retries belong to the same send; a manual retry is a new one.
    case messageSent = "assistant_message_sent"

    /// A new answer is processed and added to the dialog, even if the chat is closed.
    case responseReceived = "assistant_response_received"

    /// One per products block of a new answer, including an empty block.
    case productSelectionReceived = "assistant_product_selection_received"

    /// Final failure of a send. Cancelled and superseded requests and an intermediate 401 do not count.
    case requestFailed = "assistant_request_failed"

    /// Technical error of one of `AssistantErrorType`.
    case error = "chat_error"

    /// The chat is removed from the screen; the dialog itself continues.
    case dialogClose = "chat_dialog_close"

    /// A rating of an answer is accepted. New chat, closing and identity changes do not end the dialog.
    case dialogEnd = "chat_dialog_end"

    case newChatClicked = "assistant_new_chat_clicked"

    /// The dialogs list is shown by the user, including the return to it from a dialog opened from it.
    case dialogsOpened = "assistant_dialogs_opened"

    case dialogSelected = "assistant_dialog_selected"

    /// An accepted tap on an answer button.
    case followUrlButtonClicked = "assistant_follow_url_button_clicked"
    case supportChatButtonClicked = "assistant_support_chat_button_clicked"

    /// An accepted rating choice, sent with `dialogEnd`.
    case feedbackSubmittedPositive = "assistant_feedback_submitted_positive"
    case feedbackSubmittedNegative = "assistant_feedback_submitted_negative"

    /// The rating is saved by the service.
    case feedbackSaved = "assistant_feedback_saved"

    /// A suggestion is seen for the first time; one suggestionId links its view, click and send.
    case quickQuestionViewed = "assistant_quick_question_viewed"
    case quickQuestionClicked = "assistant_quick_question_clicked"
    case quickReplyViewed = "assistant_quick_reply_viewed"
    case quickReplyClicked = "assistant_quick_reply_clicked"

    /// A part of an answer is seen in the open chat, once per thread and answer, including history.
    case responseViewed = "assistant_response_viewed"

    var eventName: String { rawValue }

    var withTimestamp: Bool {
        switch self {
        case .dialogOpen, .error, .dialogClose, .dialogEnd: return true
        default: return false
        }
    }
}

/// Where the text of a sent question comes from. Raw values are the wire names.
internal enum AssistantMessageSource: String {
    case freeText = "free_text"
    case quickQuestion = "quick_question"
    case quickReply = "quick_reply"
}

/// Types of `AssistantLifecycleEvent.error`. Raw values are the wire names.
internal enum AssistantErrorType: String {
    case guestSessionExpired = "guest_session_expired"
    case history = "history_error"
    case dialogs = "dialogs_error"
    case feedback = "feedback_error"
}

/// Property names of assistant events.
internal enum AssistantEventProps {
    static let requestId = "requestId"
    static let messageId = "messageId"
    static let messageSource = "messageSource"
    static let durationMs = "durationMs"
    static let errorCode = "errorCode"
    static let httpStatus = "httpStatus"
    static let errorType = "error_type"
    static let errorMessage = "error_message"
    static let messageCount = "message_count"
    static let previousThreadId = "previousThreadId"
    static let url = "url"
    static let reaction = "reaction"
    static let suggestionId = "suggestionId"
    static let suggestionType = "suggestionType"
    static let suggestionText = "suggestionText"
    static let position = "position"
    static let sourceMessageId = "sourceMessageId"
}

extension AssistantErrorCode {

    /// Name of the code in analytics, the same on all platforms.
    var analyticsName: String {
        switch self {
        case .invalidConfiguration: return "InvalidConfiguration"
        case .unauthorized: return "Unauthorized"
        case .network: return "Network"
        case .timeout: return "Timeout"
        case .rateLimited: return "RateLimited"
        case .server: return "Server"
        case .invalidResponse: return "InvalidResponse"
        }
    }
}

extension AssistantApiFailure {

    /// Error code for analytics: the Shopping API code if known, otherwise the SDK one in snake case.
    var analyticsCode: String {
        if let serverCode { return serverCode }
        return code.analyticsName
            .replacingOccurrences(of: "([a-z])([A-Z])", with: "$1_$2", options: .regularExpression)
            .lowercased()
    }

    /// Error description for analytics; never contains tokens or chat text.
    var analyticsMessage: String {
        [code.analyticsName, status.map { "HTTP \($0)" }, serverCode]
            .compactMap { $0 }
            .joined(separator: " ")
    }
}

/// Snapshot of the page, customer, assistant campaign and thread an event belongs to.
/// Captured when the event happens, so events of a previous dialog are never sent on behalf of a new account.
internal struct AssistantEventScope {
    let destination: EventDestination
    let options: Options
    let pageContext: PageContext
    let customUser: User?
    let identity: SessionManager.Snapshot
    let campaignId: String?
    let threadId: String?
}

/// Sends chat lifecycle events as custom events without awaiting the result.
/// Events carry identifiers only, never chat text.
internal final class AssistantAnalytics {

    static let instance = AssistantAnalytics()

    private static let TAG = "AssistantAnalytics"

    private init() {}

    private let repository = GravityRepository.instance

    /// Sends `event` with the thread and campaign of `scope` and `extra` properties.
    func track(
        _ event: AssistantLifecycleEvent,
        scope: AssistantEventScope,
        extra: [String: String] = [:]
    ) {
        let raisedAt = Date()

        var props: [String: String] = [:]
        if let threadId = scope.threadId { props["threadId"] = threadId }
        if let campaignId = scope.campaignId { props["campaignId"] = campaignId }
        props.merge(extra) { _, new in new }
        if event.withTimestamp { props["timestamp"] = Self.isoTimestamp(raisedAt) }

        let customEvent = CustomEvent(
            type: event.eventName,
            name: event.eventName,
            customProps: props.isEmpty ? nil : props
        )

        Task { [repository] in
            // Campaigns in the response are intentionally ignored: chat analytics must not trigger campaign shows.
            let response = await repository.event(
                events: [customEvent],
                raisedAt: raisedAt,
                pageContext: scope.pageContext,
                options: scope.options,
                customerUser: scope.customUser,
                raisedIdentity: scope.identity,
                destination: scope.destination
            )

            let outcome = response != nil ? "sent" : "failed"
            GravityLogger.d(prefix: Self.TAG, "\(event.eventName) \(props) \(outcome)")
        }
    }

    /// ISO 8601 in UTC with milliseconds.
    internal static func isoTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
        return formatter.string(from: date)
    }
}

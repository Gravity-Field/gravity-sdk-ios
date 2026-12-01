import Foundation

internal enum AssistantChatItem: Identifiable, Equatable {
    case userMessage(id: String, text: String)

    /// Assistant text; `copyText` is set on the last text block of an answer and covers the whole answer.
    case assistantMessage(id: String, blocks: [AssistantTextBlock], copyText: String?)

    case productBlock(id: String, block: AssistantProductBlock)

    /// Answer button that passes its action to the app handler.
    case button(id: String, label: String)

    /// Service message in the dialog, such as a replaced session.
    case notice(id: String, text: String)

    /// Rating buttons of one answer.
    case feedback(AssistantFeedbackItem)

    var id: String {
        switch self {
        case let .userMessage(id, _): return id
        case let .assistantMessage(id, _, _): return id
        case let .productBlock(id, _): return id
        case let .button(id, _): return id
        case let .notice(id, _): return id
        case let .feedback(item): return item.id
        }
    }

    var isUserMessage: Bool {
        if case .userMessage = self { return true }
        return false
    }

    var isNotice: Bool {
        if case .notice = self { return true }
        return false
    }
}

/// Rating buttons of one answer; `reaction` is the one being sent or saved.
internal struct AssistantFeedbackItem: Equatable {
    let id: String
    let messageId: String
    let threadId: String
    var reaction: AssistantReaction?
    var status: FeedbackStatus = .idle
}

internal enum FeedbackStatus: Equatable {
    case idle
    case sending
    case saved

    /// The last attempt failed; the rating can be sent again.
    case failed
}

/// Suggestion shown on the start screen or after an answer; `position` starts at 1.
internal struct AssistantSuggestion: Equatable {
    let text: String
    let position: Int
    let source: AssistantMessageSource
}

internal struct AssistantDialogState {
    var items: [AssistantChatItem] = []
    var suggests: [String] = []
    var isSending = false

    /// A resumed dialog is being loaded; input is blocked until it is shown.
    var isLoadingHistory = false

    /// Error of the last request or history load.
    var errorText: String?

    /// Whether `errorText` is shown with a retry.
    var isErrorRetryable = true

    /// Identity of the dialog; a cleared dialog gets a new one, so its screen state starts anew.
    let key = UUID().uuidString
}

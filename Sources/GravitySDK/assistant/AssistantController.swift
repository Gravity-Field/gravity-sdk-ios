import CryptoKit
import Foundation
import SwiftUI

/// Assistant greeting from the campaign matched by the settings selector.
internal struct AssistantStartScreen: Equatable {
    let title: String
    let subtitle: String
    let suggests: [String]
}

/// User identity and page context sent with questions. Captured on the first question of a dialog
/// and replaced by the result of each successful preparation for the same user.
internal struct AssistantDialogContext {
    /// Canonical Gravity uid, not the id passed to `setUser`.
    let uid: String
    let pageContext: PageContext

    /// Campaign of the start screen, reported in dialog analytics.
    let campaignId: String?

    /// User set with `setUser` when the assistant was prepared.
    let customUser: User?

    /// Identity that dialog events are attributed to, even after the user changes.
    let identity: SessionManager.Snapshot

    /// Access mode the dialog questions are authorized with.
    let access: AssistantAccess

    /// SDK options at preparation, sent with dialog events.
    let options: Options

    /// SDK instance that prepared the dialog; its events are sent there even after reinitialization.
    let destination: EventDestination
}

/// Result of the latest successful preparation: the start screen and the context for the next dialog.
internal struct AssistantConfig {
    let startScreen: AssistantStartScreen
    let context: AssistantDialogContext

    /// Dialog to resume on the first opening, looked up locally during preparation.
    let resumeBinding: ResumeBinding?
}

/// SDK state a preparation is made with, read when it starts.
internal struct AssistantPrepareEnvironment {
    let options: Options
    let contentSettings: ContentSettings
    let customUser: User?
    let identity: SessionManager.Snapshot
    let destination: EventDestination
}

/// Outcome of a product or button action check: the result for the app, the action for the handler,
/// and whether to close the chat first.
internal struct AssistantActionPlan {
    let result: AssistantInteractionResult
    let action: AssistantAction?
    let closeChat: Bool

    init(result: AssistantInteractionResult, action: AssistantAction? = nil, closeChat: Bool = false) {
        self.result = result
        self.action = action
        self.closeChat = closeChat
    }
}

/// Assistant preparation and dialog state. The last successful preparation provides the start screen
/// and the context of the ongoing dialog; a failed one keeps it.
@MainActor
internal final class AssistantController: ObservableObject {

    private static let TAG = "Assistant"
    private static let defaultTitle = "Помощник"

    /// Covers the campaign request, the user id and the access token.
    private static let prepareTimeoutMillis: Int64 = 10_000

    private static let eventClick = "click"
    private static let eventVisibleImpression = "visible_impression"

    /// Event types that mark the whole response as shown: the SDK name and the Shopping API name.
    private static let responseShownEvents = [eventVisibleImpression, "WRIMP"]

    private static let requestError = "Не удалось получить ответ, попробуйте ещё раз"
    private static let accessError = "Нет доступа к ассистенту"
    private static let sessionExpired = "Сессия истекла, начат новый диалог"
    private static let historyError = "Не удалось загрузить диалог, попробуйте ещё раз"
    private static let prepareError = "Не удалось загрузить ассистента, попробуйте позже"
    private static let supportButtonLabel = "Обратиться в поддержку"

    /// Analytics message of an expired guest session.
    private static let guestSessionExpired = "Guest session expired"

    private static let actionFollowUrl = "follow_url"
    private static let actionOpenSupportChat = "open_support_chat"

    /// Suggestion props repeated in the message it sends.
    private static let sentSuggestionProps: Set<String> = [
        AssistantEventProps.suggestionId,
        AssistantEventProps.suggestionType,
        AssistantEventProps.sourceMessageId,
    ]

    private struct TrackedProduct {
        let product: AssistantProduct
        let events: [ShoppingEngagementEvent]
    }

    /// Action of an answer button and the id of its answer, if known.
    private struct AnswerButton {
        let action: AssistantAction
        let answerId: String?
    }

    /// Answer shown in the dialog; `key` identifies it within its thread, a local one if it has no id.
    private struct ShownAnswer {
        let threadId: String
        let answerId: String?
        let requestId: String?
        let key: String
    }

    /// Question to send with where its text came from and the props of its suggestion, if any.
    private struct Question {
        let text: String
        let source: AssistantMessageSource
        var suggestion: [String: String] = [:]
    }

    /// Gravity section, used as the Shopping API tenant.
    nonisolated private let section: String

    private let repository = GravityRepository.instance
    private let api: ShoppingApi = AssistantRepository.instance
    private let accessManager = AssistantAccessManager.instance
    private let sender = AssistantSender(api: AssistantRepository.instance, access: AssistantAccessManager.instance)
    private let resumer = AssistantResumer(
        api: AssistantRepository.instance,
        access: AssistantAccessManager.instance,
        bindings: AssistantResumeStore.shared
    )
    private let eventService = AssistantEventService.instance
    private let analytics = AssistantAnalytics.instance

    /// Earlier dialogs of the guest session, shown over the chat.
    private(set) lazy var dialogsList = AssistantDialogsList(
        api: api,
        access: accessManager,
        onLoadFailed: { [weak self] failure in self?.trackError(.dialogs, failure.analyticsMessage) },
        onGuestSessionExpired: { [weak self] in
            self?.trackError(.guestSessionExpired, Self.guestSessionExpired)
            self?.leaveExpiredSession()
        }
    )

    /// Preparation counter; a newer preparation or a reset makes the result of an older one stale.
    private var generation: Int64 = 0

    /// In-flight preparation; cancelled by a newer one or a reset.
    private var prepareTask: Task<Void, Never>?

    /// Page of the last tracked view; a retry and an opening without preparation use it.
    private var lastPageContext: PageContext?

    /// Dialog epoch; incremented on a new chat or identity change to invalidate product refs.
    private var epoch: Int64 = 0

    /// In-flight assistant request; cancelled when the dialog is cleared.
    private var requestTask: Task<Void, Never>?

    /// Dialog step number, used to keep message and block ids unique.
    private var turn: Int64 = 0

    /// Chat session id; a new one is created whenever the dialog is cleared.
    private var threadId = UUID().uuidString

    /// Last question asked; resent by `retry`.
    private var lastQuestion: Question?

    /// Whether the dialog to resume was looked up; a reset clears it, a new chat sets it.
    private var resumeChecked = false

    /// In-flight history load; cancelled when the dialog is cleared.
    private var historyTask: Task<Void, Never>?

    /// Reloads the history after a failed load; run by `retry` instead of resending the last question.
    private var historyRetry: (() -> Void)?

    /// Thread of the chat left for a dialog from the list; leaving the list returns to it.
    private var rootThreadId: String?

    /// Block ids already used in this dialog; `shelf_id` may repeat across steps.
    private var usedBlockIds: Set<String> = []

    /// Displayed products by itemId, used to resolve product refs.
    private var trackedProducts: [String: TrackedProduct] = [:]

    /// Displayed answer buttons by item id.
    private var buttonActions: [String: AnswerButton] = [:]

    /// Impressions already sent during the current chat opening, keyed by epoch and itemId.
    private var reportedImpressions: Set<String> = []

    /// Answers of the shown dialog by item id.
    private var itemAnswers: [String: ShownAnswer] = [:]

    /// Answer whose suggests are shown.
    private var suggestsAnswer: ShownAnswer?

    /// Answers already reported as viewed, keyed by thread and answer; kept for the SDK instance.
    private var viewedAnswers: Set<String> = []

    /// Suggestions already reported as viewed, by suggestionId; kept for the SDK instance.
    private var viewedSuggestions: Set<String> = []

    /// Item id of the product or button whose transition is in progress; until the chat is opened
    /// again, taps on any item are ignored.
    private var pendingTap: String?

    /// Whether the chat is on screen.
    private var isPresented = false

    /// Event sends deferred until the chat is shown.
    private var pendingDisplay: [() -> Void] = []

    /// Last successful preparation; kept when a later one fails.
    @Published private(set) var config: AssistantConfig?

    @Published private(set) var isPreparing = false

    /// Error text shown instead of the greeting when no preparation has succeeded.
    @Published private(set) var startScreenError: String?

    @Published private(set) var dialogState = AssistantDialogState()

    /// Dialog opened from the dialogs list; its chat leads back to the list. Nil for a chat started here.
    @Published private(set) var listDialog: ShoppingDialog?

    /// Context of the current dialog; captured on the first question.
    private var dialogContext: AssistantDialogContext?

    /// Context captured when the chat was opened; used for events before the first question.
    private var openContext: AssistantDialogContext?

    var productBlockBuilder: AssistantProductBlockBuilder?
    var actionHandler: AssistantActionHandler?

    /// Required before preparation; without it `prepare` is skipped.
    @Published var settings: AssistantSettings?

    var copyEnabled: Bool { settings?.copyEnabled == true }

    nonisolated init(section: String) {
        self.section = section
    }

    /// Fully resets the assistant on identity change or dispose.
    func reset() {
        generation += 1
        prepareTask?.cancel()
        prepareTask = nil
        config = nil
        isPreparing = false
        startScreenError = nil
        clearDialog()
        dialogsList.clear()
        rootThreadId = nil
        turn = 0
        resumeChecked = false
    }

    /// Called when the chat is shown. Resets impression tracking and sends events deferred while it was closed.
    /// Without a preparation, one starts for the last tracked page; the opening is reported once it succeeds.
    func onAssistantOpened(environment: () -> AssistantPrepareEnvironment) {
        reportedImpressions.removeAll()
        pendingTap = nil
        isPresented = true

        openContext = dialogContext ?? config?.context
        if config == nil && !isPreparing && startScreenError == nil { startPreparation(environment) }
        resumeIfNeeded()

        if openContext != nil { track(.dialogOpen) }

        let pending = pendingDisplay
        pendingDisplay.removeAll()
        pending.forEach { $0() }
    }

    /// Called when the chat is hidden. The main chat is kept; the dialogs list and a dialog opened
    /// from it are left, so the next opening shows the main chat.
    func onAssistantClosed() {
        isPresented = false
        track(.dialogClose)
        openContext = nil
        closeDialogs()
    }

    /// Ends the current dialog and starts a new one on the start screen; the ended dialog is no longer resumed.
    func startNewChat() {
        let context = dialogContext ?? config?.context
        let previousThreadId = threadId
        clearDialog()
        rootThreadId = nil
        resumeChecked = true
        track(.newChatClicked, [AssistantEventProps.previousThreadId: previousThreadId])
        if let context {
            let owner = ownerOf(context)
            Task { [resumer] in await resumer.clear(owner) }
        }
    }

    /// Clears the dialog; the new epoch invalidates issued product refs and pending responses.
    private func clearDialog() {
        requestTask?.cancel()
        requestTask = nil
        historyTask?.cancel()
        historyTask = nil
        historyRetry = nil

        epoch += 1
        threadId = UUID().uuidString
        lastQuestion = nil
        dialogContext = nil
        listDialog = nil
        usedBlockIds.removeAll()
        trackedProducts.removeAll()
        buttonActions.removeAll()
        itemAnswers.removeAll()
        suggestsAnswer = nil
        pendingDisplay.removeAll()
        dialogState = AssistantDialogState()
    }

    /// Analytics scope of `thread`, from the dialog context, else the opening context, else the preparation context.
    private func eventScope(_ thread: String) -> AssistantEventScope? {
        guard let context = dialogContext ?? openContext ?? config?.context else { return nil }
        return AssistantEventScope(
            destination: context.destination,
            options: context.options,
            pageContext: context.pageContext,
            customUser: context.customUser,
            identity: context.identity,
            campaignId: context.campaignId,
            threadId: thread
        )
    }

    /// Tracks `event` in `thread`, the current thread by default.
    private func track(_ event: AssistantLifecycleEvent, _ extra: [String: String] = [:], thread: String? = nil) {
        guard let scope = eventScope(thread ?? threadId) else {
            GravityLogger.i(prefix: Self.TAG, "No dialog context for \(event.eventName)")
            return
        }
        analytics.track(event, scope: scope, extra: extra)
    }

    private func trackError(
        _ type: AssistantErrorType,
        _ message: String,
        requestId: String? = nil,
        thread: String? = nil
    ) {
        var extra = [
            AssistantEventProps.errorType: type.rawValue,
            AssistantEventProps.errorMessage: message,
        ]
        if let requestId { extra[AssistantEventProps.requestId] = requestId }
        track(.error, extra, thread: thread)
    }

    /// Runs `send` now if the chat is shown, otherwise on the next opening.
    private func onDisplay(_ send: @escaping () -> Void) {
        if isPresented { send() } else { pendingDisplay.append(send) }
    }

    /// Sends a question typed by the user.
    func sendMessage(_ text: String) {
        ask(Question(text: text.trimmingCharacters(in: .whitespacesAndNewlines), source: .freeText))
    }

    /// Sends a tapped suggestion as a question.
    func sendSuggestion(_ suggestion: AssistantSuggestion) {
        let props = suggestionProps(suggestion)
        let question = Question(
            text: suggestion.text.trimmingCharacters(in: .whitespacesAndNewlines),
            source: suggestion.source,
            suggestion: props.filter { Self.sentSuggestionProps.contains($0.key) }
        )
        guard canAsk(question) else { return }

        track(suggestion.source == .quickQuestion ? .quickQuestionClicked : .quickReplyClicked, props)
        ask(question)
    }

    /// Reports a suggestion seen for the first time.
    func onSuggestionShown(_ suggestion: AssistantSuggestion) {
        guard isPresented else { return }
        let props = suggestionProps(suggestion)
        guard let suggestionId = props[AssistantEventProps.suggestionId],
              viewedSuggestions.insert(suggestionId).inserted
        else { return }

        track(suggestion.source == .quickQuestion ? .quickQuestionViewed : .quickReplyViewed, props)
    }

    /// Analytics props of `suggestion`. The id is derived from the thread, the answer that offered
    /// the suggestion, its position and text, so the same suggestion keeps it across re-renders.
    private func suggestionProps(_ suggestion: AssistantSuggestion) -> [String: String] {
        let answer = suggestion.source == .quickReply ? suggestsAnswer : nil
        let seed = [
            answer?.threadId ?? threadId,
            answer?.key ?? suggestion.source.rawValue,
            String(suggestion.position),
            suggestion.text,
        ].joined(separator: "\u{0}")

        var props = [
            AssistantEventProps.suggestionId: nameBasedUUID(seed),
            AssistantEventProps.suggestionType: suggestion.source.rawValue,
            AssistantEventProps.suggestionText: suggestion.text,
            AssistantEventProps.position: String(suggestion.position),
        ]
        if let answerId = answer?.answerId { props[AssistantEventProps.sourceMessageId] = answerId }
        return props
    }

    private func canAsk(_ question: Question) -> Bool {
        !question.text.isEmpty && !dialogState.isSending
    }

    private func ask(_ question: Question) {
        guard canAsk(question) else { return }

        lastQuestion = question
        var state = dialogState
        state.items.append(.userMessage(id: UUID().uuidString, text: question.text))
        state.suggests = []
        state.isSending = true
        state.errorText = nil
        dialogState = state
        send(question)
    }

    /// Repeats the failed step: reloads the history if it failed, otherwise sends the last
    /// question again without adding it to the dialog.
    func retry() {
        if let historyRetry {
            self.historyRetry = nil
            historyRetry()
            return
        }
        guard let question = lastQuestion, !dialogState.isSending else { return }

        var state = dialogState
        state.isSending = true
        state.errorText = nil
        dialogState = state
        send(question)
    }

    /// Starts one send of `question` with its own requestId; automatic retries stay within it.
    private func send(_ question: Question) {
        let requestId = UUID().uuidString
        let startedAt = DispatchTime.now().uptimeNanoseconds
        if request(question.text, requestId: requestId, startedAt: startedAt) {
            let extra = [
                AssistantEventProps.requestId: requestId,
                AssistantEventProps.messageSource: question.source.rawValue,
            ]
            track(.messageSent, extra.merging(question.suggestion) { current, _ in current })
        }
    }

    /// Sends the question to the assistant. Returns `false` if there is no prepared context.
    private func request(_ message: String, requestId: String, startedAt: UInt64) -> Bool {
        guard let context = dialogContext ?? config?.context else {
            GravityLogger.i(prefix: Self.TAG, "Message is sent without prepared context")
            failRequest(requestId, startedAt)
            return false
        }
        dialogContext = context

        let requestEpoch = epoch
        turn += 1
        let requestTurn = turn
        let owner = ownerOf(context)

        let payload = ShoppingGenerateRequest(
            threadId: threadId,
            resourceId: context.uid,
            messages: [ShoppingMessage(role: "user", content: message)],
            runtimeContext: ShoppingRuntimeContext(
                tenantId: section,
                uid: context.uid,
                ctx: context.pageContext
            ),
            trafficType: wireName(settings?.trafficType ?? .real)
        )

        requestTask = Task { [weak self, sender] in
            let result = await sender.send(owner, payload)

            guard let self, !Task.isCancelled, requestEpoch == self.epoch else { return }
            self.applySendResult(
                result,
                owner: owner,
                requestEpoch: requestEpoch,
                requestTurn: requestTurn,
                requestId: requestId,
                startedAt: startedAt
            )
        }

        return true
    }

    private func applySendResult(
        _ result: AssistantSendResult,
        owner: AssistantAccessOwner,
        requestEpoch: Int64,
        requestTurn: Int64,
        requestId: String,
        startedAt: UInt64
    ) {
        if let newThreadId = result.replacedThreadId {
            trackError(.guestSessionExpired, Self.guestSessionExpired, requestId: requestId)
            continueInNewThread(newThreadId)
        }

        let response: ShoppingGenerateResponse
        switch result {
        case let .success(value, _):
            response = value
        case let .failure(failure, _):
            failRequest(requestId, startedAt, failure)
            return
        }

        let items = chatItems(
            from: response.contents,
            refEpoch: requestEpoch,
            turn: requestTurn,
            format: response.messageFormat,
            answerId: response.answerId
        )
        if items.isEmpty {
            GravityLogger.i(prefix: Self.TAG, "Assistant response has nothing to render")
            failRequest(requestId, startedAt, AssistantApiFailure(.invalidResponse))
            return
        }

        suggestsAnswer = registerAnswer(items, answerId: response.answerId, requestId: requestId, turn: requestTurn)
        var state = dialogState
        state.items.append(contentsOf: withFeedback(items, response, turn: requestTurn))
        state.suggests = response.suggests
        state.isSending = false
        dialogState = state
        saveResumeBinding(owner)
        trackResponse(response, requestId: requestId, startedAt: startedAt)

        let responseEvents = response.events
        onDisplay { [eventService] in eventService.track(responseEvents, Self.responseShownEvents) }
    }

    /// Tracks a new answer added to the dialog and each of its product blocks.
    private func trackResponse(_ response: ShoppingGenerateResponse, requestId: String, startedAt: UInt64) {
        var ids = [AssistantEventProps.requestId: requestId]
        if let answerId = response.answerId { ids[AssistantEventProps.messageId] = answerId }
        track(.responseReceived, ids.merging(durationProp(startedAt)) { _, new in new })

        for content in response.contents {
            if case .products = content { track(.productSelectionReceived, ids) }
        }
    }

    /// Links the items of an answer to it for `onAnswerItemShown`.
    private func registerAnswer(
        _ items: [AssistantChatItem],
        answerId: String?,
        requestId: String?,
        turn: Int64
    ) -> ShownAnswer {
        let answer = ShownAnswer(
            threadId: threadId,
            answerId: answerId,
            requestId: requestId,
            key: answerId ?? "local-\(epoch)-\(turn)"
        )
        for item in items { itemAnswers[item.id] = answer }
        return answer
    }

    /// Reports the answer of a dialog item seen in the open chat, once per thread and answer.
    func onAnswerItemShown(_ itemId: String) {
        guard isPresented, let answer = itemAnswers[itemId] else { return }
        guard viewedAnswers.insert("\(answer.threadId)\u{0}\(answer.key)").inserted else { return }

        var extra: [String: String] = [:]
        if let answerId = answer.answerId { extra[AssistantEventProps.messageId] = answerId }
        if let requestId = answer.requestId { extra[AssistantEventProps.requestId] = requestId }
        track(.responseViewed, extra, thread: answer.threadId)
    }

    /// Ends sending with an error. Must be called on every failure, otherwise input stays blocked.
    private func failRequest(_ requestId: String, _ startedAt: UInt64, _ failure: AssistantApiFailure? = nil) {
        var state = dialogState
        state.isSending = false
        let unauthorized = failure?.code == .unauthorized
        state.errorText = unauthorized ? Self.accessError : Self.requestError
        state.isErrorRetryable = !unauthorized
        dialogState = state

        var extra = durationProp(startedAt)
        extra[AssistantEventProps.requestId] = requestId
        if let failure {
            extra[AssistantEventProps.errorCode] = failure.analyticsCode
            if let status = failure.status { extra[AssistantEventProps.httpStatus] = String(status) }
        }
        track(.requestFailed, extra)
    }

    private func durationProp(_ startedAt: UInt64) -> [String: String] {
        let millis = (DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000
        return [AssistantEventProps.durationMs: String(millis)]
    }

    /// Moves the dialog to a new thread after its guest session expired. Answers of the old
    /// session can no longer be rated; the notice precedes the question being sent, if any.
    private func continueInNewThread(_ newThreadId: String) {
        threadId = newThreadId

        var items = dialogState.items.filter { item in
            if case let .feedback(feedback) = item { return feedback.status == .saved }
            return true
        }
        let notice = AssistantChatItem.notice(id: "notice-\(newThreadId)", text: Self.sessionExpired)
        if dialogState.isSending, let questionIndex = items.lastIndex(where: { $0.isUserMessage }) {
            items.insert(notice, at: questionIndex)
        } else {
            items.append(notice)
        }
        dialogState.items = items
    }

    /// Adds rating buttons after the last text or product block; answers without an id or with
    /// a support button are not rated. A `savedReaction` makes the rating final.
    private func withFeedback(
        _ items: [AssistantChatItem],
        _ response: ShoppingGenerateResponse,
        turn: Int64,
        savedReaction: AssistantReaction? = nil
    ) -> [AssistantChatItem] {
        guard let messageId = response.assistantMessageId?.nonBlank else { return items }
        let hasSupportButton = response.contents.contains { content in
            if case let .button(_, action, _, _) = content { return action == Self.actionOpenSupportChat }
            return false
        }
        if hasSupportButton { return items }

        let index = items.lastIndex { item in
            switch item {
            case .assistantMessage, .productBlock: return true
            default: return false
            }
        }
        guard let index else { return items }

        let feedback = AssistantFeedbackItem(
            id: "feedback-\(turn)",
            messageId: messageId,
            threadId: threadId,
            reaction: savedReaction,
            status: savedReaction == nil ? .idle : .saved
        )
        var result = items
        result.insert(.feedback(feedback), at: index + 1)
        return result
    }

    /// Sends a rating of an answer. Ignored while its rating is being sent or after it was saved.
    func rate(_ itemId: String, _ reaction: AssistantReaction) {
        let item = dialogState.items.lazy.compactMap { item -> AssistantFeedbackItem? in
            if case let .feedback(feedback) = item, feedback.id == itemId { return feedback }
            return nil
        }.first
        guard let item, item.status != .sending, item.status != .saved else { return }
        guard let context = dialogContext else { return }

        let requestEpoch = epoch
        let owner = ownerOf(context)
        let request = ShoppingFeedbackRequest(
            tenantId: section,
            resourceId: context.uid,
            threadId: item.threadId,
            messageId: item.messageId,
            reaction: reaction.rawValue
        )
        updateFeedback(itemId) { feedback in
            feedback.reaction = reaction
            feedback.status = .sending
        }

        let answer = [AssistantEventProps.messageId: item.messageId]
        track(reaction == .like ? .feedbackSubmittedPositive : .feedbackSubmittedNegative, answer, thread: item.threadId)
        track(.dialogEnd, [AssistantEventProps.messageCount: String(userMessageCount())], thread: item.threadId)

        Task { [weak self, api, accessManager] in
            let result = await accessManager.execute(owner) { token in await api.feedback(request, token: token) }
            guard let self, requestEpoch == self.epoch else { return }

            switch result {
            case let .success(saved):
                self.updateFeedback(itemId) { feedback in
                    feedback.reaction = saved
                    feedback.status = .saved
                }
                self.track(
                    .feedbackSaved,
                    answer.merging([AssistantEventProps.reaction: saved.rawValue]) { _, new in new },
                    thread: item.threadId
                )

            case let .failure(failure, guestSessionExpired):
                self.updateFeedback(itemId) { feedback in
                    feedback.reaction = nil
                    feedback.status = .failed
                }
                if guestSessionExpired {
                    self.trackError(.guestSessionExpired, Self.guestSessionExpired, thread: item.threadId)
                    self.leaveExpiredSession()
                } else {
                    self.trackError(.feedback, failure.analyticsMessage, thread: item.threadId)
                }
            }
        }
    }

    /// Questions of the current thread, including loaded ones; at least one once it has answers.
    /// Messages above a session notice belong to the replaced thread.
    private func userMessageCount() -> Int {
        let items = dialogState.items.reversed().prefix { !$0.isNotice }
        let count = items.filter { $0.isUserMessage }.count
        return items.isEmpty ? count : max(count, 1)
    }

    /// Moves the dialog to a new thread after its guest session expired outside of a question.
    /// A question being sent or a history being loaded handles the expiry itself.
    private func leaveExpiredSession() {
        if dialogState.isSending || dialogState.isLoadingHistory { return }
        rootThreadId = nil
        let newThreadId = UUID().uuidString
        if dialogState.items.isEmpty {
            threadId = newThreadId
        } else {
            continueInNewThread(newThreadId)
        }
    }

    private func updateFeedback(_ itemId: String, _ update: (inout AssistantFeedbackItem) -> Void) {
        dialogState.items = dialogState.items.map { item in
            guard case var .feedback(feedback) = item, feedback.id == itemId else { return item }
            update(&feedback)
            return .feedback(feedback)
        }
    }

    /// Restores the dialog found during preparation on the first opening. The loading state is
    /// set synchronously so that the start screen is not shown before the history.
    private func resumeIfNeeded() {
        guard !resumeChecked, let resume = settings?.resume, resume.enabled, let prepared = config else { return }
        if !dialogState.items.isEmpty || dialogState.isSending { return }
        resumeChecked = true

        guard let binding = prepared.resumeBinding else { return }
        threadId = binding.threadId
        loadHistory(ownerOf(prepared.context), prepared.context, threadId: binding.threadId, limit: resume.messageLimit)
    }

    /// Whether the dialogs list can be opened: it is enabled and the chat uses guest access.
    var canOpenDialogs: Bool {
        settings?.dialogsListEnabled == true && (dialogContext ?? config?.context)?.access == .guest
    }

    /// Whether the chat shows a dialog: its messages, their loading or its load error.
    private var hasDialog: Bool {
        !dialogState.items.isEmpty || dialogState.isLoadingHistory || historyRetry != nil
    }

    func openDialogs() {
        guard canOpenDialogs, let context = dialogContext ?? config?.context else { return }
        dialogsList.open(ownerOf(context), activeThreadId: hasDialog ? threadId : nil)
        track(.dialogsOpened)
    }

    /// Closes the list. Leaving it under a dialog opened from it returns to the chat the list was
    /// first opened from, or to a new chat if that one had no messages.
    func closeDialogs() {
        dialogsList.close()
        guard listDialog != nil else { return }

        let root = rootThreadId
        rootThreadId = nil
        if root == threadId && hasDialog {
            listDialog = nil
            return
        }

        let context = config?.context ?? dialogContext
        clearDialog()
        resumeChecked = true
        if let root, let context { showThread(context, root) }
    }

    /// Returns from a dialog opened from the list to the list as it was left; the dialog stays current.
    func backToDialogs() {
        guard let context = dialogContext ?? config?.context, canOpenDialogs else {
            listDialog = nil
            return
        }
        dialogsList.reopen(ownerOf(context), activeThreadId: threadId)
        track(.dialogsOpened)
    }

    /// Shows the selected dialog as opened from the list; with quick selections the last one wins.
    /// The shown dialog is kept as is, another one replaces it. The chat the list was first opened
    /// from is remembered for `closeDialogs`.
    func selectDialog(_ dialog: ShoppingDialog) {
        guard let context = config?.context ?? dialogContext else { return }
        track(.dialogSelected, thread: dialog.threadId)
        let root = listDialog == nil ? (hasDialog ? threadId : nil) : rootThreadId
        let isShown = dialog.threadId == threadId && hasDialog
        dialogsList.hide()
        if !isShown { clearDialog() }
        rootThreadId = root
        listDialog = dialog
        if !isShown { showThread(context, dialog.threadId) }
    }

    /// Shows `thread` in the cleared dialog; once loaded, it becomes the dialog to resume.
    private func showThread(_ context: AssistantDialogContext, _ thread: String) {
        resumeChecked = true
        threadId = thread
        let limit = (settings?.resume ?? AssistantResume()).messageLimit
        loadHistory(ownerOf(context), context, threadId: thread, limit: limit, rememberThread: true)
    }

    /// Loads `historyThreadId` into the empty dialog; a failure is shown with a retry.
    /// With `rememberThread` an available thread becomes the dialog to resume.
    private func loadHistory(
        _ owner: AssistantAccessOwner,
        _ context: AssistantDialogContext,
        threadId historyThreadId: String,
        limit: Int,
        rememberThread: Bool = false
    ) {
        var state = dialogState
        state.isLoadingHistory = true
        state.errorText = nil
        dialogState = state

        let loadEpoch = epoch
        historyTask = Task { [weak self, resumer] in
            let result = await resumer.load(owner, threadId: historyThreadId, limit: limit)
            guard let self, !Task.isCancelled, loadEpoch == self.epoch else { return }
            self.applyHistoryResult(
                result,
                owner: owner,
                context: context,
                threadId: historyThreadId,
                limit: limit,
                rememberThread: rememberThread
            )
        }
    }

    private func applyHistoryResult(
        _ result: HistoryLoadResult,
        owner: AssistantAccessOwner,
        context: AssistantDialogContext,
        threadId historyThreadId: String,
        limit: Int,
        rememberThread: Bool
    ) {
        historyTask = nil
        switch result {
        case let .loaded(history):
            applyHistory(history, context: context)
            if rememberThread { saveResumeBinding(owner) }

        case .empty:
            dialogState.isLoadingHistory = false
            if rememberThread { saveResumeBinding(owner) }

        case let .notFound(sessionExpired):
            if sessionExpired {
                trackError(.guestSessionExpired, Self.guestSessionExpired, thread: historyThreadId)
            }
            threadId = UUID().uuidString
            listDialog = nil
            rootThreadId = nil
            dialogState.isLoadingHistory = false

        case let .failed(failure):
            trackError(.history, failure.analyticsMessage, thread: historyThreadId)
            historyRetry = { [weak self] in
                self?.loadHistory(owner, context, threadId: historyThreadId, limit: limit, rememberThread: rememberThread)
            }
            var state = dialogState
            state.isLoadingHistory = false
            state.errorText = Self.historyError
            state.isErrorRetryable = true
            dialogState = state
        }
    }

    /// Shows loaded messages as the current dialog with the suggests of the last answer.
    private func applyHistory(_ history: ShoppingHistory, context: AssistantDialogContext) {
        var items: [AssistantChatItem] = []
        var suggests: [String] = []
        var lastAnswer: ShownAnswer?

        for (index, item) in history.items.enumerated() {
            switch item {
            case let .question(_, text):
                items.append(.userMessage(id: "history-\(epoch)-\(index)", text: text))

            case let .answer(response, reaction):
                turn += 1
                let answerTurn = turn
                let answerItems = chatItems(
                    from: response.contents,
                    refEpoch: epoch,
                    turn: answerTurn,
                    format: response.messageFormat,
                    answerId: response.answerId
                )
                let savedReaction = reaction.flatMap(AssistantReaction.init(rawValue:))
                items.append(contentsOf: withFeedback(answerItems, response, turn: answerTurn, savedReaction: savedReaction))
                suggests = response.suggests
                lastAnswer = registerAnswer(answerItems, answerId: response.answerId, requestId: nil, turn: answerTurn)
            }
        }

        if items.isEmpty {
            GravityLogger.i(prefix: Self.TAG, "History has nothing to render")
            dialogState.isLoadingHistory = false
            return
        }

        dialogContext = latest(context)
        suggestsAnswer = lastAnswer
        var state = dialogState
        state.items = items
        state.suggests = suggests
        state.isLoadingHistory = false
        dialogState = state
    }

    /// Remembers the current thread as the dialog to resume, if resuming is enabled.
    private func saveResumeBinding(_ owner: AssistantAccessOwner) {
        guard settings?.resume.enabled == true else { return }
        let boundThreadId = threadId
        Task { [resumer] in await resumer.save(owner, threadId: boundThreadId) }
    }

    private func ownerOf(_ context: AssistantDialogContext) -> AssistantAccessOwner {
        AssistantAccessOwner(section: section, uid: context.uid, access: context.access)
    }

    /// The prepared context if it belongs to the same user as `context`, otherwise `context`.
    private func latest(_ context: AssistantDialogContext) -> AssistantDialogContext {
        guard let prepared = config?.context, ownerOf(prepared) == ownerOf(context) else { return context }
        return prepared
    }

    private func wireName(_ trafficType: AssistantTrafficType) -> String {
        switch trafficType {
        case .real: return "real"
        case .test: return "test"
        }
    }

    private func chatItems(
        from contents: [ShoppingContent],
        refEpoch: Int64,
        turn: Int64,
        format: AssistantMessageFormat,
        answerId: String?
    ) -> [AssistantChatItem] {
        let items: [AssistantChatItem] = contents.enumerated().compactMap { index, content in
            switch content {
            case let .message(value):
                return .assistantMessage(
                    id: "message-\(turn)-\(index)",
                    blocks: AssistantMarkdown.parse(value, format: format),
                    copyText: nil
                )

            case let .products(title, shelfId, products):
                let blockId: String
                if let shelfId = shelfId?.nonBlank, usedBlockIds.insert(shelfId).inserted {
                    blockId = shelfId
                } else {
                    blockId = "block-\(turn)-\(index)"
                }

                return .productBlock(
                    id: blockId,
                    block: AssistantProductBlock(
                        blockId: blockId,
                        title: title,
                        products: assistantProducts(from: products, refEpoch: refEpoch, blockId: blockId)
                    )
                )

            case let .button(value, action, url, payload):
                return buttonItem(
                    value: value,
                    action: action,
                    url: url,
                    payload: payload,
                    id: "button-\(turn)-\(index)",
                    answerId: answerId
                )
            }
        }
        return withCopyText(items)
    }

    /// Puts the text of the whole answer on its last text block.
    private func withCopyText(_ items: [AssistantChatItem]) -> [AssistantChatItem] {
        var lastIndex: Int?
        var texts: [String] = []
        for (index, item) in items.enumerated() {
            guard case let .assistantMessage(_, blocks, _) = item else { continue }
            lastIndex = index
            if let text = AssistantMarkdown.plainText(blocks).nonBlank { texts.append(text) }
        }
        guard let lastIndex, !texts.isEmpty,
              case let .assistantMessage(id, blocks, _) = items[lastIndex]
        else { return items }

        var result = items
        result[lastIndex] = .assistantMessage(id: id, blocks: blocks, copyText: texts.joined(separator: "\n\n"))
        return result
    }

    /// Builds a button the app can handle; unknown actions, invalid URLs and unhandled buttons are skipped.
    private func buttonItem(
        value: String?,
        action: String,
        url: String?,
        payload: [String: JSONValue],
        id: String,
        answerId: String?
    ) -> AssistantChatItem? {
        let label = value?.nonBlank
        let resolved: (action: AssistantAction, label: String)?
        switch action {
        case Self.actionFollowUrl:
            if let label,
               let link = url?.trimmingCharacters(in: .whitespacesAndNewlines),
               isAbsoluteHttpUrl(link),
               let parsed = URL(string: link) {
                resolved = (.followUrl(parsed), label)
            } else {
                resolved = nil
            }
        case Self.actionOpenSupportChat:
            resolved = (.openSupportChat(payload: payload), label ?? Self.supportButtonLabel)
        default:
            resolved = nil
        }
        guard let resolved else {
            GravityLogger.i(prefix: Self.TAG, "Button \(action) is not supported")
            return nil
        }

        guard let handler = actionHandler, handler.canHandle(resolved.action) else {
            GravityLogger.i(prefix: Self.TAG, "No handler for button \(action)")
            return nil
        }

        buttonActions[id] = AnswerButton(action: resolved.action, answerId: answerId)
        return .button(id: id, label: resolved.label)
    }

    private func assistantProducts(
        from products: [ShoppingProduct],
        refEpoch: Int64,
        blockId: String
    ) -> [AssistantProduct] {
        products.enumerated().map { index, product in
            let itemId = "\(blockId):\(index)"

            let assistantProduct = AssistantProduct(
                itemId: itemId,
                ref: AssistantProductRef(epoch: refEpoch, itemId: itemId),
                name: product.name,
                sku: product.sku,
                url: product.url,
                imageUrl: product.imageUrl,
                price: product.price,
                brand: product.brand,
                features: product.features,
                categoryId: product.categoryId,
                isStm: product.isStm
            )

            let resolved = assistantProduct.withCanOpen(canOpen(assistantProduct))
            trackedProducts[itemId] = TrackedProduct(product: resolved, events: product.events)
            return resolved
        }
    }

    /// Validates a product action and, if accepted, sends its tracking.
    /// Closing the chat and invoking the handler are left to the caller.
    func planProductAction(
        _ ref: AssistantProductRef,
        _ action: AssistantProductAction
    ) -> AssistantActionPlan {
        guard ref.epoch == epoch else {
            GravityLogger.i(prefix: Self.TAG, "Product ref from epoch \(ref.epoch) is stale")
            return AssistantActionPlan(result: .staleReference)
        }

        guard let tracked = trackedProducts[ref.itemId] else {
            GravityLogger.i(prefix: Self.TAG, "Unknown product ref \(ref.itemId)")
            return AssistantActionPlan(result: .staleReference)
        }

        if action == .visibleImpression {
            guard isPresented, !dialogsList.isOpen else {
                GravityLogger.d(prefix: Self.TAG, "Product \(ref.itemId) is hidden with the chat")
                return AssistantActionPlan(result: .notActionable)
            }
            guard reportedImpressions.insert("\(ref.epoch):\(ref.itemId)").inserted else {
                GravityLogger.d(prefix: Self.TAG, "Product \(ref.itemId) is already seen in this chat")
                return AssistantActionPlan(result: .duplicate)
            }

            GravityLogger.d(prefix: Self.TAG, "Product \(ref.itemId) became visible")
            eventService.track(tracked.events, [Self.eventVisibleImpression])
            return AssistantActionPlan(result: .accepted)
        }

        if let pendingTap {
            GravityLogger.d(prefix: Self.TAG, "Transition to \(pendingTap) is already started")
            return AssistantActionPlan(result: .duplicate)
        }

        let assistantAction = AssistantAction.openProduct(tracked.product)

        guard let handler = actionHandler, handler.canHandle(assistantAction) else {
            GravityLogger.i(prefix: Self.TAG, "No handler for \(action) on \(ref.itemId)")
            return AssistantActionPlan(result: .notActionable)
        }

        GravityLogger.d(prefix: Self.TAG, "Product \(ref.itemId) is tapped")
        pendingTap = ref.itemId
        eventService.track(tracked.events, [Self.eventClick])

        return AssistantActionPlan(
            result: .accepted,
            action: assistantAction,
            closeChat: true
        )
    }

    /// Validates a tap on an answer button. An accepted tap closes the chat
    /// before the handler is called; repeated taps are ignored.
    func planButtonAction(_ itemId: String) -> AssistantActionPlan {
        guard let button = buttonActions[itemId] else {
            GravityLogger.i(prefix: Self.TAG, "Unknown button \(itemId)")
            return AssistantActionPlan(result: .staleReference)
        }

        if let pendingTap {
            GravityLogger.d(prefix: Self.TAG, "Transition to \(pendingTap) is already started")
            return AssistantActionPlan(result: .duplicate)
        }

        guard let handler = actionHandler, handler.canHandle(button.action) else {
            GravityLogger.i(prefix: Self.TAG, "No handler for button \(itemId)")
            return AssistantActionPlan(result: .notActionable)
        }

        pendingTap = itemId
        trackButtonClick(button)
        return AssistantActionPlan(result: .accepted, action: button.action, closeChat: true)
    }

    private func trackButtonClick(_ button: AnswerButton) {
        var extra: [String: String] = [:]
        if let answerId = button.answerId { extra[AssistantEventProps.messageId] = answerId }

        switch button.action {
        case let .followUrl(url):
            extra[AssistantEventProps.url] = url.absoluteString
            track(.followUrlButtonClicked, extra)
        case .openSupportChat:
            track(.supportChatButtonClicked, extra)
        default:
            break
        }
    }

    private func canOpen(_ product: AssistantProduct) -> Bool {
        let hasTarget = product.sku?.nonBlank != nil || isHttpUrl(product.url)
        guard hasTarget else { return false }

        guard let handler = actionHandler else { return false }
        return handler.canHandle(.openProduct(product))
    }

    private func isHttpUrl(_ url: String?) -> Bool {
        guard let url, url.nonBlank != nil else { return false }
        return url.hasPrefix("http://") || url.hasPrefix("https://")
    }

    private func isAbsoluteHttpUrl(_ url: String) -> Bool {
        guard isHttpUrl(url), !url.contains(where: { $0.isWhitespace }),
              let schemeEnd = url.range(of: "://")
        else { return false }
        let host = url[schemeEnd.upperBound...].prefix { !"/?#".contains($0) }
        guard let first = host.first else { return false }
        return first.isLetter || first.isNumber
    }

    /// Prepares the assistant for the tracked `pageContext` in the background; a newer preparation replaces it.
    func prepare(_ pageContext: PageContext, environment: () -> AssistantPrepareEnvironment) {
        lastPageContext = pageContext
        startPreparation(environment)
    }

    /// Repeats the preparation for the last tracked page after it failed.
    func retryPrepare(environment: () -> AssistantPrepareEnvironment) {
        startPreparation(environment)
    }

    /// Starts a preparation for the last tracked page. Without valid settings, the builder, the handler
    /// or a tracked page it is skipped; the open chat then shows the preparation error.
    private func startPreparation(_ environment: () -> AssistantPrepareEnvironment) {
        generation += 1
        prepareTask?.cancel()
        prepareTask = nil
        isPreparing = false
        startScreenError = nil

        if let problem = preparationProblem() {
            GravityLogger.i(prefix: Self.TAG, "Assistant is not prepared: \(problem)")
            if isPresented && config == nil { startScreenError = Self.prepareError }
            return
        }
        guard let settings, let pageContext = lastPageContext else { return }

        let myGeneration = generation
        let environment = environment()
        isPreparing = true
        prepareTask = Task { [weak self] in
            guard let self else { return }
            let prepared = await self.loadConfig(settings, pageContext, environment)
            guard !Task.isCancelled, myGeneration == self.generation else { return }

            self.prepareTask = nil
            self.isPreparing = false
            if let prepared {
                self.applyConfig(prepared)
            } else if self.config == nil {
                self.startScreenError = Self.prepareError
            }
        }
    }

    /// Why a preparation cannot start, or nil if it can.
    private func preparationProblem() -> String? {
        guard let settings else { return "Assistant settings are not set" }
        if settings.selector.trimmingCharacters(in: .whitespaces).isEmpty { return "Assistant selector is blank" }
        if let resumeError = settings.resume.validationError { return resumeError }
        if productBlockBuilder == nil || actionHandler == nil {
            return "Product block builder or action handler is not registered"
        }
        if lastPageContext == nil { return "No tracked view to prepare the assistant for" }
        return nil
    }

    /// Makes `prepared` current for the start screen, the ongoing dialog and the open chat.
    private func applyConfig(_ prepared: AssistantConfig) {
        config = prepared
        dialogContext = dialogContext.map { latest($0) }
        guard isPresented else { return }

        let reportOpen = openContext == nil
        openContext = dialogContext ?? prepared.context
        resumeIfNeeded()
        if reportOpen { track(.dialogOpen) }
    }

    /// Loads the start screen and the dialog context; nil if the assistant cannot be shown.
    private func loadConfig(
        _ settings: AssistantSettings,
        _ pageContext: PageContext,
        _ environment: AssistantPrepareEnvironment
    ) async -> AssistantConfig? {
        let selector = settings.selector
        let startedAt = DispatchTime.now().uptimeNanoseconds

        let outcome: GravityDataResponse<ContentResponse>?? = await PreparationDeadline.run(
            timeout: Double(Self.prepareTimeoutMillis) / 1000
        ) {
            await GravityRepository.instance.chooseBySelectorWithDetails(
                selector: selector,
                options: environment.options,
                contentSettings: environment.contentSettings,
                customerUser: environment.customUser,
                pageContext: pageContext,
                identityGeneration: environment.identity.generation
            )
        }

        if Task.isCancelled { return nil }

        guard let chosen = outcome else {
            return notPrepared("Preparation timed out")
        }

        guard let response = chosen?.data else {
            return notPrepared("No response for \(selector)")
        }

        let variations = response.data.flatMap { $0.payload }
        let rawConfigs = variations.flatMap { $0.contents }.compactMap { $0.custom?.json }

        if rawConfigs.isEmpty {
            return notPrepared("No assistant configuration for \(selector)")
        }

        if Set(rawConfigs).count > 1 {
            return notPrepared("Several different configurations for \(selector)")
        }

        guard let rawConfig = rawConfigs.first?.data(using: .utf8),
              let json = try? JSONDecoder().decode(JSONValue.self, from: rawConfig),
              let configJson = json.objectValue
        else {
            return notPrepared("Malformed assistant custom.json")
        }

        guard let enabled = configJson["enabled"] else {
            return notPrepared("Assistant configuration has no enabled flag")
        }

        if enabled.boolValue != true {
            return notPrepared("Assistant is disabled for \(selector)")
        }

        let responseUid = response.user?.uid
        let knownUid = repository.userForRequest(environment.customUser).uid
        let uid = (responseUid?.isEmpty == false ? responseUid : nil)
            ?? (knownUid?.isEmpty == false ? knownUid : nil)
        guard let uid else {
            return notPrepared("No user uid for \(selector)")
        }

        let elapsedMillis = Int64((DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000)
        let remainingMillis = Self.prepareTimeoutMillis - elapsedMillis
        let owner = AssistantAccessOwner(section: section, uid: uid, access: settings.access)
        var token: AssistantApiResult<String>?
        if remainingMillis > 0 {
            token = await PreparationDeadline.run(timeout: Double(remainingMillis) / 1000) { [accessManager] in
                await accessManager.token(owner)
            }
        }

        if Task.isCancelled { return nil }

        switch token {
        case nil:
            return notPrepared("Preparation timed out")
        case let .failure(failure)?:
            return notPrepared("No Shopping API token: \(failure.analyticsMessage)")
        case .success?:
            break
        }

        var resumeBinding: ResumeBinding?
        if settings.resume.enabled {
            resumeBinding = await resumer.binding(owner, ttlMillis: settings.resume.ttlMillis)
        }

        let suggests = (configJson["suggests"]?.arrayValue ?? [])
            .compactMap { $0.stringValue?.nonBlank }

        let campaignId = variations
            .first { variation in variation.contents.contains { $0.custom?.json != nil } }?
            .campaignId

        let title = configJson["title"]?.stringValue
        return AssistantConfig(
            startScreen: AssistantStartScreen(
                title: title?.nonBlank ?? Self.defaultTitle,
                subtitle: configJson["subtitle"]?.stringValue ?? "",
                suggests: suggests
            ),
            context: AssistantDialogContext(
                uid: uid,
                pageContext: pageContext,
                campaignId: campaignId,
                customUser: environment.customUser,
                identity: environment.identity,
                access: settings.access,
                options: environment.options,
                destination: environment.destination
            ),
            resumeBinding: resumeBinding
        )
    }

    /// Logs why the assistant is not prepared; the reason is not reported to analytics.
    private func notPrepared(_ reason: String) -> AssistantConfig? {
        GravityLogger.i(prefix: Self.TAG, "Assistant is not prepared: \(reason)")
        return nil
    }
}

/// Name-based UUID (version 3) of `seed`; the same seed gives the same id on every platform.
internal func nameBasedUUID(_ seed: String) -> String {
    var bytes = Array(Insecure.MD5.hash(data: Data(seed.utf8)))
    bytes[6] = (bytes[6] & 0x0f) | 0x30
    bytes[8] = (bytes[8] & 0x3f) | 0x80
    let uuid = UUID(uuid: (
        bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
        bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
    ))
    return uuid.uuidString.lowercased()
}

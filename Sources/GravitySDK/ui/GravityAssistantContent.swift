import SwiftUI
import UIKit

internal let titleColor = Color(red: 0x10 / 255, green: 0x18 / 255, blue: 0x28 / 255)
internal let subtitleColor = Color(red: 0x66 / 255, green: 0x70 / 255, blue: 0x85 / 255)
internal let suggestBackground = Color(red: 0xF2 / 255, green: 0xF4 / 255, blue: 0xF7 / 255)
private let suggestTextColor = Color(red: 0x34 / 255, green: 0x40 / 255, blue: 0x54 / 255)
private let avatarColor = Color(red: 0xFF / 255, green: 0x8A / 255, blue: 0x00 / 255)
internal let userBubbleColor = Color(red: 0x7F / 255, green: 0x56 / 255, blue: 0xD9 / 255)
private let assistantBubbleColor = Color(red: 0xF2 / 255, green: 0xF4 / 255, blue: 0xF7 / 255)
internal let loaderColor = Color(red: 0xFE / 255, green: 0x73 / 255, blue: 0x16 / 255)
internal let errorColor = Color(red: 0xB4 / 255, green: 0x23 / 255, blue: 0x18 / 255)
private let errorBubbleColor = Color(red: 0xFE / 255, green: 0xE4 / 255, blue: 0xE2 / 255)
private let retryIconColor = Color(red: 0xF0 / 255, green: 0x44 / 255, blue: 0x38 / 255)
private let dividerColor = Color(red: 0xEA / 255, green: 0xEC / 255, blue: 0xF0 / 255)

internal let contentPadding: CGFloat = 16
private let itemSpacing: CGFloat = 12

/// Extra bottom scroll inset so the last message does not touch the edge.
private let bottomScrollExtra: CGFloat = 16
private let welcomeAvatarSize: CGFloat = 88
private let messageAvatarSize: CGFloat = 28

/// Offset of assistant content from the chat edge: the avatar and the gap after it.
private let messageIndent: CGFloat = messageAvatarSize + 8

private let copiedLabelSeconds: Double = 2

private let feedbackButtonSize: CGFloat = 44
private let feedbackIconSize: CGFloat = 18

/// Fallback loader height until the chat suggestions have been measured.
private let loaderMinHeight: CGFloat = 40

private let suggestFontSize: CGFloat = 14
private let suggestSpacing: CGFloat = 8

/// Image of the assistant set by the app; the built-in avatar if nil.
private struct AssistantImageKey: EnvironmentKey {
    static let defaultValue: AssistantImage? = nil
}

private extension EnvironmentValues {
    var assistantImage: AssistantImage? {
        get { self[AssistantImageKey.self] }
        set { self[AssistantImageKey.self] = newValue }
    }
}

/// Assistant screen: the chat and, over it, the list of earlier dialogs.
/// Product blocks are rendered by the app via `AssistantProductBlockBuilder`.
internal struct GravityAssistantContent: View {

    @ObservedObject var controller: AssistantController
    @ObservedObject var dialogsList: AssistantDialogsList
    let onButtonClick: (String) -> Void
    let onRetryPrepare: () -> Void
    let onClose: () -> Void

    var body: some View {
        // Both screens stay in the hierarchy, so the hidden one keeps its scroll position and draft.
        ZStack {
            AssistantChat(
                controller: controller,
                isVisible: !dialogsList.isOpen,
                onButtonClick: onButtonClick,
                onRetryPrepare: onRetryPrepare,
                onClose: onClose
            )
            .assistantLayer(visible: !dialogsList.isOpen)

            AssistantDialogsScreen(
                dialogsList: dialogsList,
                onSelect: { controller.selectDialog($0) },
                onBack: { controller.closeDialogs() },
                onClose: onClose
            )
            .assistantLayer(visible: dialogsList.isOpen)
        }
        .background(Color.white.ignoresSafeArea())
        .environment(\.assistantImage, controller.settings?.image)
    }
}

private extension View {
    /// A hidden layer keeps its state and is moved off screen, so app views that track
    /// their on-screen frame, such as product cards, see it as not visible.
    func assistantLayer(visible: Bool) -> some View {
        opacity(visible ? 1 : 0)
            .offset(x: visible ? 0 : UIScreen.main.bounds.width * 2)
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
    }
}

/// Chat screen: header, start screen or dialog, and the input. A dialog opened from the
/// list shows its title with the way back instead of the chat actions.
private struct AssistantChat: View {

    @ObservedObject var controller: AssistantController
    let isVisible: Bool
    let onButtonClick: (String) -> Void
    let onRetryPrepare: () -> Void
    let onClose: () -> Void

    @State private var viewport: CGRect = .zero

    private var startScreen: AssistantStartScreen? { controller.config?.startScreen }
    private var state: AssistantDialogState { controller.dialogState }

    var body: some View {
        VStack(spacing: 0) {
            if let listDialog = controller.listDialog {
                AssistantBackHeader(
                    title: listDialog.title ?? dialogUntitled,
                    onBack: {
                        hideKeyboard()
                        controller.backToDialogs()
                    },
                    onClose: onClose
                )
            } else {
                AssistantHeader(
                    showNewChat: (!state.items.isEmpty || state.errorText != nil) && startScreen != nil,
                    showDialogs: controller.canOpenDialogs,
                    onNewChat: { controller.startNewChat() },
                    onOpenDialogs: {
                        hideKeyboard()
                        controller.openDialogs()
                    },
                    onClose: onClose
                )
            }

            AssistantDivider()

            VStack(spacing: 0) {
                if state.items.isEmpty && state.errorText == nil {
                    AssistantWelcome(
                        startScreen: startScreen,
                        isPreparing: controller.isPreparing || state.isLoadingHistory,
                        errorText: controller.startScreenError,
                        onRetry: onRetryPrepare,
                        onSuggestTap: { controller.sendSuggestion($0) },
                        onSuggestShown: { controller.onSuggestionShown($0) }
                    )
                } else {
                    AssistantDialogList(
                        state: state,
                        productBlockBuilder: controller.productBlockBuilder,
                        copyEnabled: controller.copyEnabled,
                        onSuggestTap: { controller.sendSuggestion($0) },
                        onSuggestShown: { controller.onSuggestionShown($0) },
                        onAnswerItemShown: { controller.onAnswerItemShown($0) },
                        onButtonClick: onButtonClick,
                        onFeedback: { controller.rate($0, $1) },
                        onRetry: { controller.retry() }
                    )
                    .id(state.key)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(FrameReader(frame: $viewport))
            .environment(\.assistantViewport, isVisible ? viewport : .zero)

            AssistantDivider()

            AssistantInput(
                enabled: !state.isSending
                    && !state.isLoadingHistory
                    && state.errorText == nil
                    && (!state.items.isEmpty || (startScreen != nil && !controller.isPreparing)),
                onSend: { controller.sendMessage($0) }
            )
        }
    }

    private func hideKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}

internal struct AssistantDivider: View {
    var body: some View {
        Rectangle()
            .fill(dividerColor)
            .frame(height: 1)
    }
}

private struct AssistantHeader: View {
    let showNewChat: Bool
    let showDialogs: Bool
    let onNewChat: () -> Void
    let onOpenDialogs: () -> Void
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            if showNewChat {
                HeaderButton(systemName: "plus", label: "New chat", action: onNewChat)
            }

            if showDialogs {
                HeaderButton(systemName: "list.bullet", label: "Dialogs", action: onOpenDialogs)
            }

            Spacer()

            HeaderButton(systemName: "xmark", label: "Close", action: onClose)
        }
        .padding(.horizontal, 8)
    }
}

/// Header of a nested screen: back, the screen title and close.
internal struct AssistantBackHeader: View {
    let title: String
    let onBack: () -> Void
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            HeaderButton(systemName: "chevron.left", label: "Back", action: onBack)

            Text(title)
                .font(.system(size: 17))
                .foregroundColor(titleColor)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            HeaderButton(systemName: "xmark", label: "Close", action: onClose)
        }
        .padding(.horizontal, 8)
    }
}

private struct HeaderButton: View {
    let systemName: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .foregroundColor(titleColor)
                .frame(width: 44, height: 44)
        }
        .accessibilityLabel(label)
    }
}

private struct AssistantWelcome: View {
    let startScreen: AssistantStartScreen?
    let isPreparing: Bool
    let errorText: String?
    let onRetry: () -> Void
    let onSuggestTap: (AssistantSuggestion) -> Void
    let onSuggestShown: (AssistantSuggestion) -> Void

    var body: some View {
        if isPreparing {
            Spacer()
            ProgressView()
                .progressViewStyle(CircularProgressViewStyle(tint: loaderColor))
            Spacer()
        } else if startScreen == nil, let errorText {
            Spacer()
            AssistantErrorRow(text: errorText, onRetry: onRetry, centered: true)
            Spacer()
        } else if let startScreen {
            GeometryReader { geometry in
                ScrollView {
                    VStack(spacing: 0) {
                        WelcomeImage()

                        if !startScreen.title.isEmpty {
                            Text(startScreen.title)
                                .font(.system(size: 22))
                                .foregroundColor(titleColor)
                                .multilineTextAlignment(.center)
                                .padding(.top, 24)
                        }

                        if !startScreen.subtitle.isEmpty {
                            Text(startScreen.subtitle)
                                .font(.system(size: 16))
                                .foregroundColor(subtitleColor)
                                .multilineTextAlignment(.center)
                                .padding(.top, 8)
                        }

                        if !startScreen.suggests.isEmpty {
                            AssistantSuggests(
                                suggests: startScreen.suggests,
                                source: .quickQuestion,
                                origin: nil,
                                centered: true,
                                onSuggestTap: onSuggestTap,
                                onSuggestShown: onSuggestShown
                            )
                            .padding(.top, 24)
                        }
                    }
                    .padding(.horizontal, 24)
                    .frame(maxWidth: .infinity, minHeight: geometry.size.height)
                }
            }
        } else {
            Spacer()
        }
    }
}

private struct AssistantDialogList: View {
    let state: AssistantDialogState
    let productBlockBuilder: AssistantProductBlockBuilder?
    let copyEnabled: Bool
    let onSuggestTap: (AssistantSuggestion) -> Void
    let onSuggestShown: (AssistantSuggestion) -> Void
    let onAnswerItemShown: (String) -> Void
    let onButtonClick: (String) -> Void
    let onFeedback: (String, AssistantReaction) -> Void
    let onRetry: () -> Void

    /// Measured heights are kept here because the lazy list may remove the measured rows.
    @State private var suggestsHeight: CGFloat = 0
    @State private var lastQuestionHeight: CGFloat = 0
    @State private var isRestored = false
    @State private var contentWidth: CGFloat = 0

    private var lastQuestionId: String? {
        state.items.last { $0.isUserMessage }?.id
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // Spacing is top padding of each row, so scrolling to a question keeps the gap above it.
                LazyVStack(spacing: 0) {
                    ForEach(state.items) { item in
                        row(for: item)
                            .padding(.top, topSpacing(for: item))
                            .id(item.id)
                    }

                    if state.isSending {
                        sendingRow
                            .padding(.top, itemSpacing)
                            .id("sending")
                    }

                    if let error = state.errorText, !state.isSending {
                        AssistantErrorRow(text: error, onRetry: state.isErrorRetryable ? onRetry : nil)
                            .padding(.top, itemSpacing)
                            .id("error")
                    }

                    if !state.suggests.isEmpty, !state.isSending {
                        AssistantSuggests(
                            suggests: state.suggests,
                            source: .quickReply,
                            origin: state.items.last?.id,
                            centered: false,
                            onSuggestTap: onSuggestTap,
                            onSuggestShown: onSuggestShown
                        )
                        .padding(.horizontal, contentPadding)
                        .background(HeightReader(height: $suggestsHeight))
                        .padding(.top, itemSpacing)
                        .id("suggests")
                    }
                }
                .padding(.top, contentPadding)
                .padding(.bottom, contentPadding + bottomScrollExtra)
                .background(WidthReader(width: $contentWidth))
            }
            .onAppear {
                if let id = lastQuestionId { proxy.scrollTo(id, anchor: .top) }
                isRestored = true
            }
            // Use the new value, not `lastQuestionId`: the closure still sees the previous render.
            .onChange(of: ScrollTrigger(lastQuestionId: lastQuestionId, isSending: state.isSending)) {
                scroll(proxy, to: $0.lastQuestionId)
            }
        }
    }

    private struct ScrollTrigger: Equatable {
        let lastQuestionId: String?
        let isSending: Bool
    }

    /// Scrolls the given question to the top so its answer is read from the beginning.
    private func scroll(_ proxy: ScrollViewProxy, to id: String?) {
        guard isRestored, let id else { return }
        withAnimation { proxy.scrollTo(id, anchor: .top) }
    }

    /// The rating row sits right under its answer: its buttons already have inner space.
    private func topSpacing(for item: AssistantChatItem) -> CGFloat {
        if item.id == state.items.first?.id { return 0 }
        if case .feedback = item { return 0 }
        return itemSpacing
    }

    @ViewBuilder
    private func row(for item: AssistantChatItem) -> some View {
        switch item {
        case let .userMessage(id, text):
            MessageBubble(
                text: text,
                alignment: .trailing,
                backgroundColor: userBubbleColor,
                textColor: .white
            )
            .background(
                id == lastQuestionId ? HeightReader(height: $lastQuestionHeight) : nil
            )

        case let .assistantMessage(id, blocks, copyText):
            AssistantMessageRow(blocks: blocks, copyText: copyEnabled ? copyText : nil)
                .onAssistantShown(key: id) { onAnswerItemShown(id) }

        case let .productBlock(id, block):
            ProductBlockRow(
                block: block,
                productBlockBuilder: productBlockBuilder,
                availableWidth: contentWidth
            )
            .onAssistantShown(key: id) { onAnswerItemShown(id) }

        case let .button(id, label):
            AnswerButton(label: label, onTap: { onButtonClick(id) })
                .onAssistantShown(key: id) { onAnswerItemShown(id) }

        case let .feedback(feedback):
            FeedbackRow(item: feedback, onFeedback: { onFeedback(feedback.id, $0) })

        case let .notice(_, text):
            Text(text)
                .font(.system(size: 13))
                .foregroundColor(subtitleColor)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, contentPadding)
        }
    }

    /// Loader row that fills the space freed by the suggestions, minus the new question.
    private var sendingRow: some View {
        HStack(spacing: itemSpacing) {
            ProgressView()
                .progressViewStyle(CircularProgressViewStyle(tint: loaderColor))

            Text("Изучаю вопрос...")
                .font(.system(size: 15))
                .foregroundColor(subtitleColor)

            Spacer()
        }
        .frame(minHeight: loaderMinHeight)
        .padding(.horizontal, contentPadding)
        .frame(
            maxWidth: .infinity,
            minHeight: max(suggestsHeight - lastQuestionHeight - itemSpacing, loaderMinHeight),
            alignment: .topLeading
        )
    }
}

/// Product block spanning the full chat width; horizontal insets are left to the app.
private struct ProductBlockRow: View {
    let block: AssistantProductBlock
    let productBlockBuilder: AssistantProductBlockBuilder?
    let availableWidth: CGFloat

    var body: some View {
        if let productBlockBuilder {
            if availableWidth > 0 {
                productBlockBuilder.build(
                    block: block,
                    layout: AssistantProductLayout(availableWidth: availableWidth)
                )
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            Text("Не удалось показать подборку товаров")
                .font(.system(size: 14))
                .foregroundColor(errorColor)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, contentPadding)
        }
    }
}

/// Assistant reply: avatar on the left and a text bubble; `copyText` adds the copy action.
private struct AssistantMessageRow: View {
    let blocks: [AssistantTextBlock]
    let copyText: String?

    var body: some View {
        HStack(alignment: .top, spacing: messageIndent - messageAvatarSize) {
            AssistantAvatar(size: messageAvatarSize)

            VStack(alignment: .leading, spacing: 0) {
                AssistantRichText(blocks: blocks, fontSize: 15, color: titleColor)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(assistantBubbleColor)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

                if let copyText {
                    CopyAction(text: copyText)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, contentPadding)
    }
}

/// Copies the answer text; the label confirms the copy for a moment.
private struct CopyAction: View {
    let text: String

    @State private var copies = 0
    @State private var copied = false

    var body: some View {
        Button(action: copy) {
            Text(copied ? "Скопировано" : "Копировать")
                .font(.system(size: 13))
                .foregroundColor(subtitleColor)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
        }
        .buttonStyle(PlainButtonStyle())
        .padding(.top, 4)
    }

    private func copy() {
        UIPasteboard.general.string = text
        copies += 1
        copied = true
        let copy = copies
        DispatchQueue.main.asyncAfter(deadline: .now() + copiedLabelSeconds) {
            if copies == copy { copied = false }
        }
    }
}

/// Like and dislike of an answer; both are locked while sending and after saving.
private struct FeedbackRow: View {
    let item: AssistantFeedbackItem
    let onFeedback: (AssistantReaction) -> Void

    private var enabled: Bool { item.status == .idle || item.status == .failed }

    var body: some View {
        HStack(spacing: 0) {
            button(.like, systemName: "hand.thumbsup.fill", label: "Нравится")
            button(.dislike, systemName: "hand.thumbsdown.fill", label: "Не нравится")

            if item.status == .failed {
                Text("Не удалось отправить оценку")
                    .font(.system(size: 13))
                    .foregroundColor(errorColor)
                    .padding(.leading, 8)
            }

            Spacer(minLength: 0)
        }
        // The icon of the first button lines up with the answer text.
        .padding(.leading, contentPadding + messageIndent - (feedbackButtonSize - feedbackIconSize) / 2)
        .padding(.trailing, contentPadding)
    }

    private func button(_ reaction: AssistantReaction, systemName: String, label: String) -> some View {
        Button(action: { onFeedback(reaction) }) {
            Image(systemName: systemName)
                .resizable()
                .scaledToFit()
                .frame(width: feedbackIconSize, height: feedbackIconSize)
                .foregroundColor(item.reaction == reaction ? userBubbleColor : subtitleColor)
                .frame(width: feedbackButtonSize, height: feedbackButtonSize)
                .contentShape(Rectangle())
        }
        .disabled(!enabled)
        .accessibilityLabel(label)
    }
}

/// Answer button aligned with the assistant messages.
private struct AnswerButton: View {
    let label: String
    let onTap: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onTap) {
                Text(label)
                    .font(.system(size: 15))
                    .foregroundColor(userBubbleColor)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.white)
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(userBubbleColor, lineWidth: 1)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .buttonStyle(PlainButtonStyle())

            Spacer(minLength: 0)
        }
        .padding(.leading, contentPadding + messageIndent)
        .padding(.trailing, contentPadding)
    }
}

/// Request error: a red message bubble with a retry button in place of the avatar;
/// without `onRetry` the slot stays empty.
internal struct AssistantErrorRow: View {
    let text: String
    let onRetry: (() -> Void)?
    var centered = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if centered { Spacer(minLength: 0) }

            if let onRetry {
                Button(action: onRetry) {
                    Image(systemName: "arrow.clockwise")
                        .foregroundColor(retryIconColor)
                        .frame(width: messageAvatarSize, height: messageAvatarSize)
                }
                .accessibilityLabel("Retry")
            } else {
                Color.clear.frame(width: messageAvatarSize, height: messageAvatarSize)
            }

            Text(text)
                .font(.system(size: 15))
                .foregroundColor(errorColor)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(errorBubbleColor)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

            Spacer(minLength: 0)
        }
        .padding(.horizontal, contentPadding)
    }
}

private struct AssistantInput: View {
    let enabled: Bool
    let onSend: (String) -> Void

    /// Kept local so that typing does not re-render the whole conversation.
    @State private var draft = ""

    private var canSend: Bool {
        enabled && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 0) {
            TextField("Спросите ассистента", text: $draft, onCommit: send)
                .font(.system(size: 15))
                .foregroundColor(titleColor)
                .accentColor(userBubbleColor)
                .disabled(!enabled)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(suggestBackground)
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))

            Button(action: send) {
                Image(systemName: "paperplane.fill")
                    .foregroundColor(canSend ? userBubbleColor : subtitleColor)
                    .frame(width: 48, height: 48)
            }
            .disabled(!canSend)
            .accessibilityLabel("Send")
        }
        .padding(.leading, contentPadding)
        .padding(.trailing, 8)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    private func send() {
        guard canSend else { return }
        onSend(draft)
        draft = ""
    }
}

/// The app image in its own size, or the built-in avatar.
private struct WelcomeImage: View {
    @Environment(\.assistantImage) private var image

    var body: some View {
        if let image {
            Image(uiImage: image.image)
                .resizable()
                .scaledToFill()
                .frame(width: image.width, height: image.height)
                .clipped()
        } else {
            AssistantAvatar(size: welcomeAvatarSize)
        }
    }
}

/// The app image cropped to a circle, or the built-in avatar.
private struct AssistantAvatar: View {
    let size: CGFloat

    @Environment(\.assistantImage) private var image

    var body: some View {
        if let image {
            Image(uiImage: image.image)
                .resizable()
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(Circle())
        } else {
            Image(systemName: "face.smiling")
                .resizable()
                .scaledToFit()
                .foregroundColor(.white)
                .frame(width: size * 0.6, height: size * 0.6)
                .frame(width: size, height: size)
                .background(avatarColor)
                .clipShape(Circle())
        }
    }
}

private struct MessageBubble: View {
    let text: String
    let alignment: HorizontalAlignment
    let backgroundColor: Color
    let textColor: Color

    var body: some View {
        HStack(spacing: 0) {
            if alignment == .trailing { Spacer(minLength: 0) }

            Text(text)
                .font(.system(size: 15))
                .foregroundColor(textColor)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(backgroundColor)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

            if alignment == .leading { Spacer(minLength: 0) }
        }
        .padding(.horizontal, contentPadding)
    }
}

/// Suggestion chips wrapped into rows. Laid out manually because `Layout` requires iOS 16.
private struct AssistantSuggests: View {
    let suggests: [String]
    let source: AssistantMessageSource

    /// What offered the suggests; suggests of a new origin are reported as shown again.
    let origin: String?

    let centered: Bool
    let onSuggestTap: (AssistantSuggestion) -> Void
    let onSuggestShown: (AssistantSuggestion) -> Void

    @State private var availableWidth: CGFloat = 0

    var body: some View {
        VStack(alignment: centered ? .center : .leading, spacing: suggestSpacing) {
            ForEach(Array(rows().enumerated()), id: \.offset) { _, row in
                HStack(spacing: suggestSpacing) {
                    ForEach(row, id: \.self) { index in
                        chip(AssistantSuggestion(text: suggests[index], position: index + 1, source: source))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
        .background(WidthReader(width: $availableWidth))
    }

    private func chip(_ suggestion: AssistantSuggestion) -> some View {
        Button(action: { onSuggestTap(suggestion) }) {
            Text(suggestion.text)
                .font(.system(size: suggestFontSize))
                .foregroundColor(suggestTextColor)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(suggestBackground)
                .clipShape(Capsule())
        }
        .buttonStyle(PlainButtonStyle())
        .onAssistantShown(key: [origin ?? "", String(suggestion.position), suggestion.text]) {
            onSuggestShown(suggestion)
        }
    }

    /// Splits suggestion indices into rows greedily, wrapping a chip that does not fit the remaining width.
    private func rows() -> [[Int]] {
        guard availableWidth > 0 else { return suggests.indices.map { [$0] } }

        var rows: [[Int]] = []
        var current: [Int] = []
        var currentWidth: CGFloat = 0

        for index in suggests.indices {
            let width = Self.chipWidth(suggests[index])
            let needed = current.isEmpty ? width : currentWidth + suggestSpacing + width

            if !current.isEmpty, needed > availableWidth {
                rows.append(current)
                current = [index]
                currentWidth = width
            } else {
                current.append(index)
                currentWidth = needed
            }
        }

        if !current.isEmpty { rows.append(current) }
        return rows
    }

    private static func chipWidth(_ suggest: String) -> CGFloat {
        let font = UIFont.systemFont(ofSize: suggestFontSize)
        let textWidth = (suggest as NSString)
            .size(withAttributes: [.font: font])
            .width
        // Must match the chip's horizontal padding.
        return ceil(textWidth) + 32
    }
}

/// Writes the non-zero height of the view it is attached to into `height`.
private struct HeightReader: View {
    @Binding var height: CGFloat

    var body: some View {
        GeometryReader { geometry in
            Color.clear.preference(key: SizePreferenceKey.self, value: geometry.size.height)
        }
        .onPreferenceChange(SizePreferenceKey.self) { value in
            if value > 0 { height = value }
        }
    }
}

/// Writes the non-zero width of the view it is attached to into `width`.
private struct WidthReader: View {
    @Binding var width: CGFloat

    var body: some View {
        GeometryReader { geometry in
            Color.clear.preference(key: SizePreferenceKey.self, value: geometry.size.width)
        }
        .onPreferenceChange(SizePreferenceKey.self) { value in
            if value > 0 { width = value }
        }
    }
}

/// Writes the global frame of the view it is attached to into `frame`.
private struct FrameReader: View {
    @Binding var frame: CGRect

    var body: some View {
        GeometryReader { geometry in
            Color.clear.preference(key: FramePreferenceKey.self, value: geometry.frame(in: .global))
        }
        .onPreferenceChange(FramePreferenceKey.self) { frame = $0 }
    }
}

private struct SizePreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct FramePreferenceKey: PreferenceKey {
    static var defaultValue: CGRect = .zero

    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        value = nextValue()
    }
}

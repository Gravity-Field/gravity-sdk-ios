import SwiftUI

private let dialogsTitle = "Диалоги"
internal let dialogUntitled = "Без названия"
private let dialogsEmpty = "Здесь появятся ваши диалоги"
private let dialogsLoadError = "Не удалось загрузить историю диалогов, попробуйте ещё раз"
private let dialogsLoadMore = "Показать ещё"

/// Dialogs list shown in place of the chat. Rows go from the newest to the oldest; the next
/// page is loaded on demand. Back returns to the chat.
internal struct AssistantDialogsScreen: View {

    @ObservedObject var dialogsList: AssistantDialogsList
    let onSelect: (ShoppingDialog) -> Void
    let onBack: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            AssistantBackHeader(title: dialogsTitle, onBack: onBack, onClose: onClose)
            AssistantDivider()

            VStack(spacing: 0) {
                content
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var content: some View {
        let state = dialogsList.state

        if state.refresh.isFailed {
            AssistantErrorRow(text: dialogsLoadError, onRetry: { dialogsList.retry() })
                .padding(.top, contentPadding)
            Spacer()
        } else if state.refresh == .loading || !state.isLoaded {
            Spacer()
            ProgressView()
                .progressViewStyle(CircularProgressViewStyle(tint: loaderColor))
            Spacer()
        } else if dialogsList.dialogs.isEmpty {
            Spacer()
            Text(dialogsEmpty)
                .font(.system(size: 15))
                .foregroundColor(subtitleColor)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Spacer()
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(dialogsList.dialogs) { dialog in
                        DialogRow(
                            dialog: dialog,
                            isActive: dialog.threadId == dialogsList.activeThreadId,
                            onTap: { onSelect(dialog) }
                        )
                    }

                    footer(state)
                }
            }
        }
    }

    @ViewBuilder
    private func footer(_ state: PagedList<ShoppingDialog>) -> some View {
        if state.append == .loading {
            ProgressView()
                .progressViewStyle(CircularProgressViewStyle(tint: loaderColor))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
        } else if state.append.isFailed {
            AssistantErrorRow(text: dialogsLoadError, onRetry: { dialogsList.retry() })
                .padding(.vertical, 12)
        } else if state.canLoadMore {
            Button(action: { dialogsList.loadMore() }) {
                Text(dialogsLoadMore)
                    .font(.system(size: 15))
                    .foregroundColor(userBubbleColor)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
        }
    }
}

private struct DialogRow: View {
    let dialog: ShoppingDialog
    let isActive: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 2) {
                Text(dialog.title ?? dialogUntitled)
                    .font(.system(size: 15))
                    .foregroundColor(titleColor)
                    .lineLimit(1)

                if let updatedAt = dialog.updatedAt {
                    Text(Self.dialogTime(updatedAt))
                        .font(.system(size: 13))
                        .foregroundColor(subtitleColor)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, contentPadding)
            .padding(.vertical, 12)
            .background(isActive ? suggestBackground : Color.white)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
    }

    /// Time for today's dialogs, the date for older ones; the year only if it is not the current one.
    private static func dialogTime(_ date: Date) -> String {
        let calendar = Calendar.current
        let formatter = DateFormatter()
        if calendar.isDateInToday(date) {
            formatter.timeStyle = .short
            formatter.dateStyle = .none
        } else if calendar.component(.year, from: date) == calendar.component(.year, from: Date()) {
            formatter.setLocalizedDateFormatFromTemplate("d MMM")
        } else {
            formatter.setLocalizedDateFormatFromTemplate("d MMM y")
        }
        return formatter.string(from: date)
    }
}

import GravitySDK
import SwiftUI

private let snackbarBackground = Color(red: 0x99 / 255, green: 0xE2 / 255, blue: 0xB4 / 255)
private let snackbarContentColor = Color(red: 0x05 / 255, green: 0x4F / 255, blue: 0x31 / 255)

private let pageContext = PageContext(
    type: .homepage,
    data: [],
    location: "homepage"
)

/// Demo screen of a visit. The entry button comes from the home screen; opening this screen tracks the view.
struct AssistantDemoView: View {

    @ObservedObject var assistantEntry: AssistantEntrySession

    @State private var snackbarMessage: String?
    @State private var snackbarDismiss: Task<Void, Never>?

    var body: some View {
        ZStack {
            Text("Ваш экран с ассистентом")

            if let entry = assistantEntry.entry, entry.enabled {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        AssistantEntryButton(title: entry.title) {
                            GravitySDK.instance.openAssistant()
                        }
                    }
                }
                .padding(16)
            }

            if let message = snackbarMessage {
                VStack {
                    Spacer()
                    AssistantSnackbar(message: message)
                }
                .padding(16)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Assistant demo")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            GravitySDK.instance.trackView(pageContext: pageContext)
        }
        .onReceive(AssistantActionHandlerImpl.shared.messages) { message in
            snackbarDismiss?.cancel()
            snackbarMessage = message
            snackbarDismiss = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 4 * 1_000_000_000)
                guard !Task.isCancelled else { return }
                snackbarMessage = nil
            }
        }
    }
}

private struct AssistantEntryButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "face.smiling")
                Text(title)
            }
            .font(.system(size: 16, weight: .medium))
            .foregroundColor(.white)
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .background(Color(red: 0x7F / 255, green: 0x56 / 255, blue: 0xD9 / 255))
            .clipShape(Capsule())
        }
    }
}

private struct AssistantSnackbar: View {
    let message: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
            Text(message)
            Spacer(minLength: 0)
        }
        .foregroundColor(snackbarContentColor)
        .padding(16)
        .background(snackbarBackground)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

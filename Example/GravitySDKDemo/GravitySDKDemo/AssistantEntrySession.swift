import Foundation
import GravitySDK

private let logTag = "GravitySDK"
private let assistantEntrySelector = "assistant_sdk_entry"

/// Whether the assistant entry is on, and the label of its button.
struct AssistantEntry {
    let enabled: Bool
    let title: String
}

/// The assistant entry for this process. The home screen requests it once; later screens only read `entry`.
@MainActor
final class AssistantEntrySession: ObservableObject {

    @Published private(set) var entry: AssistantEntry?

    private var started = false

    /// Starts the single entry request. Another call does nothing.
    func load() {
        guard !started else { return }
        started = true
        Task { entry = await fetch() }
    }

    private func fetch() async -> AssistantEntry? {
        // The screen does not affect this response, so the context here is arbitrary.
        let response = await GravitySDK.instance.getContentBySelector(
            selector: assistantEntrySelector,
            pageContext: PageContext(type: .homepage, data: [], location: "homepage")
        )
        let parsed = parse(response)
        if parsed == nil || parsed?.enabled == false {
            print("\(logTag): Assistant entry is disabled")
        }
        return parsed
    }

    private func parse(_ response: ContentResponse?) -> AssistantEntry? {
        guard let raw = response?.data
            .first?
            .payload
            .first?
            .contents
            .first?
            .custom?
            .json,
            let data = raw.data(using: .utf8)
        else { return nil }

        guard let json = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            print("\(logTag): Failed to parse assistant entry")
            return nil
        }

        return AssistantEntry(
            enabled: json["enabled"]?.boolValue ?? false,
            title: json["title"]?.stringValue ?? ""
        )
    }
}

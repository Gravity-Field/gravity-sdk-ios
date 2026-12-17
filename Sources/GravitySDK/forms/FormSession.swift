import Combine
import Foundation

final class FormSession: ObservableObject {
    enum FinishReason: Equatable { case submitted, explicitClose, dismiss, invalidated }
    struct Submission {
        let event: CustomEvent
        let effects: [FormEffect]
        let snapshot: [String: JSONValue]
    }
    let objectWillChange = ObservableObjectPublisher()
    let pageContext: PageContext
    private var containsForms: Bool
    private var acceptedSubmission = false
    var hasFormElements: Bool { scoped { containsForms } }
    private let lock = NSRecursiveLock()
    private var values: [String: JSONValue] = [:]
    private var submitting = false
    private var finished = false
    private var reason: FinishReason?
    var finishReason: FinishReason? { scoped { reason } }
    internal var isOwnerCurrent: Bool { scoped { valid() } }
    private var owner = UUID()
    private var pending: [UUID: (owner: UUID, closed: Bool)] = [:]
    private let valid: () -> Bool
    var currentOwner: UUID { scoped { owner } }
    func enableForms() { scoped { containsForms = true } }
    private func containsFormElements(_ elements: [Element]) -> Bool {
        elements.contains { $0.formInput != nil || $0.onClick?.action == .submitForm }
    }
    func didShow(elements: [Element]) {
        scoped {
            // Input-free steps retain the result of the preceding form.
            if containsFormElements(elements) { acceptedSubmission = false }
        }
    }
    func acceptSubmission(destinationElements: [Element]? = nil) {
        scoped {
            guard !finished, valid() else { return }
            acceptedSubmission = destinationElements.map { !containsFormElements($0) } ?? true
        }
    }
    func blocksUnknownAction(elements: [Element]) -> Bool {
        scoped { containsForms && (!acceptedSubmission || containsFormElements(elements)) }
    }
    func owns(_ token: UUID) -> Bool { scoped { owner == token && !finished && valid() } }
    func isTransferring(owner token: UUID) -> Bool { scoped { pending.values.contains { $0.owner == token } } }
    func beginTransition(owner token: UUID, exclusive: Bool = false) -> UUID? {
        scoped {
            guard owns(token), !exclusive || pending.isEmpty else { return nil }
            let id = UUID()
            pending[id] = (token, false)
            return id
        }
    }
    @discardableResult func completeTransition(_ token: UUID, destination: UUID?) -> Bool {
        scoped {
            guard let transition = pending.removeValue(forKey: token) else { return false }
            guard !finished, valid() else { return false }
            if let destination {
                owner = destination
                return true
            }
            if transition.closed && owner == transition.owner && !pending.values.contains(where: { $0.owner == owner })
            {
                _ = finish(acceptedSubmission ? .submitted : .dismiss)
            }
            return false
        }
    }
    func sourceDismissed(owner token: UUID) {
        scoped {
            guard owner == token else { return }
            let transfers = pending.filter { $0.value.owner == token }
            if transfers.isEmpty {
                _ = finish(acceptedSubmission ? .submitted : .dismiss)
            } else {
                for (id, transition) in transfers { pending[id] = (transition.owner, true) }
            }
        }
    }
    init(
        pageContext: PageContext = PageContext(type: .other, data: [], location: ""),
        hasFormElements: Bool = false, isValid: @escaping () -> Bool = { true }
    ) {
        self.pageContext = pageContext
        self.containsForms = hasFormElements
        valid = isValid
    }
    private func scoped<T>(_ block: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return block()
    }
    var state: [String: JSONValue] { scoped { values } }
    var isSubmitting: Bool { scoped { submitting } }
    var isFinished: Bool { scoped { finished || !valid() } }
    func setValue(_ value: JSONValue, for attribute: String) {
        scoped {
            guard !submitting, !finished, valid(), attribute != "submitted" else { return }
            if values[attribute] != value { acceptedSubmission = false }
            notify()
            values[attribute] = value
        }
    }
    private func notify() {
        // Never invoke host Combine subscribers while holding session state or
        // the SDK's identity gate; UI refresh reads the committed snapshot.
        DispatchQueue.main.async { [weak self] in self?.objectWillChange.send() }
    }
    func visibleElements(_ elements: [Element]) -> [Element] {
        scoped { elements.filter { $0.visibleWhen?.evaluate(values) ?? true } }
    }
    func canSubmit(_ elements: [Element]) -> Bool {
        scoped {
            !submitting && !finished && valid()
                && visibleElements(elements).allSatisfy { element in
                    element.formInput.map { $0.isValid(values[$0.attributeName]) } ?? true
                }
        }
    }
    func beginSubmission(action: FormAction, elements: [Element], variation: CampaignVariation?) -> Submission? {
        scoped {
            guard canSubmit(elements) else { return nil }
            let visibleInputs = visibleElements(elements).compactMap(\.formInput)
            var snapshot: [String: JSONValue] = [:]
            for input in visibleInputs where input.attributeName != "submitted" {
                snapshot[input.attributeName] = values[input.attributeName] ?? .null
            }
            var props = snapshot.mapValues(\.formString)
            if let variation {
                props["campaignId"] = variation.campaignId
                props["experienceId"] = variation.experienceId
            }
            notify()
            submitting = true
            values["submitted"] = .string("true")
            return Submission(
                event: CustomEvent(type: action.event.type, name: action.event.name, customProps: props),
                effects: action.effects(for: snapshot), snapshot: snapshot)
        }
    }
    internal func executeEffects(_ submission: Submission, perform: (FormEffect) async throws -> Void) async {
        defer { endSubmit(acceptingSubmission: submission.effects.allSatisfy { $0.kind == .none }) }
        for effect in submission.effects {
            guard !isFinished else { return }
            do { try await perform(effect) } catch {
                GravityLogger.e("Form", "Form effect callback failed")
                if effect.kind != .none && effect.kind != .openStep { _ = finish(.submitted) }
            }
            if effect.kind != .none { return }
        }
    }
    func endSubmit(acceptingSubmission: Bool = false) {
        scoped {
            // Commit acceptance before an input can become editable again.
            if acceptingSubmission, !finished, valid() { acceptedSubmission = true }
            notify()
            submitting = false
        }
    }
    @discardableResult func finish(_ reason: FinishReason) -> Bool {
        scoped {
            guard !finished else { return false }
            notify()
            finished = true
            self.reason = reason
            submitting = false
            pending.removeAll()
            return true
        }
    }
}

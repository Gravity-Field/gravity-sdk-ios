import XCTest

@testable import GravitySDK

final class FormSessionTests: XCTestCase {
    private func element(_ object: [String: Any]) throws -> Element {
        try FormDecoding.decode(Element.self, from: JSONSerialization.data(withJSONObject: object))
    }
    private func action(_ effects: [[String: Any]], routes: [[String: Any]] = []) throws -> FormAction {
        try FormDecoding.decode(
            FormAction.self,
            from: JSONSerialization.data(withJSONObject: [
                "event": ["type": "survey", "name": "Survey"], "default": ["do": effects], "routes": routes,
            ]))
    }
    func testVisibleDuplicateConstraintsAndSnapshotAreTheSameAsButtonValidity() throws {
        let required = try element(["type": "text-input", "attributeName": "shared", "required": true])
        let minimum = try element(["type": "text_input", "attributeName": "shared", "minLength": 3])
        let hidden = try element([
            "type": "textInput", "attributeName": "hidden", "required": true,
            "visibleWhen": ["attributeName": "show", "operator": "equal", "value": "yes"],
        ])
        let session = FormSession()
        let fields = [required, minimum, hidden]
        session.setValue(.string("ab"), for: "shared")
        session.setValue(.string(" retained "), for: "hidden")
        XCTAssertFalse(session.canSubmit(fields))
        XCTAssertNil(
            session.beginSubmission(action: try action([["effect": "none"]]), elements: fields, variation: nil))
        XCTAssertNil(session.state["submitted"])
        session.setValue(.string(" abc "), for: "shared")
        XCTAssertTrue(session.canSubmit(fields))
        let submission = try XCTUnwrap(
            session.beginSubmission(action: try action([["effect": "none"]]), elements: fields, variation: nil))
        XCTAssertEqual(submission.snapshot, ["shared": .string(" abc ")])
        XCTAssertEqual(submission.event.customProps, ["shared": " abc "])
        session.setValue(.string("ignored while submitting"), for: "shared")
        XCTAssertEqual(session.state["shared"], .string(" abc "))
        XCTAssertNil(
            session.beginSubmission(action: try action([["effect": "none"]]), elements: fields, variation: nil))
        session.endSubmit()
        session.setValue(.string("yes"), for: "show")
        XCTAssertEqual(session.visibleElements(fields).count, 3)
        XCTAssertEqual(session.state["hidden"], .string(" retained "))
    }
    func testRoutesUsePreSubmittedVisibleSnapshotAndNoneAllowsAnotherSubmit() throws {
        let field = try element(["type": "text-input", "attributeName": "score"])
        let action = try self.action(
            [["effect": "none"]],
            routes: [
                [
                    "when": ["attributeName": "submitted", "operator": "equal", "value": "true"],
                    "do": [["effect": "close"]],
                ],
                [
                    "when": ["attributeName": "score", "operator": "equal", "value": "good"],
                    "do": [["effect": "open_step", "step": 2]],
                ],
            ])
        let session = FormSession()
        session.setValue(.string("good"), for: "score")
        let first = try XCTUnwrap(session.beginSubmission(action: action, elements: [field], variation: nil))
        XCTAssertEqual(first.effects.first?.kind, .openStep)
        XCTAssertNil(first.snapshot["submitted"])
        session.endSubmit()
        let second = try XCTUnwrap(session.beginSubmission(action: action, elements: [field], variation: nil))
        XCTAssertEqual(second.effects.first?.kind, .openStep)
        XCTAssertNil(second.event.customProps?["submitted"])
    }
    func testNoneEffectsAcceptBeforeInputsBecomeEditableAndAnImmediateEditRestoresProtection() async throws {
        let field = try element(["type": "text-input", "attributeName": "answer"])
        let session = FormSession(hasFormElements: true)
        session.setValue(.string("sent"), for: "answer")
        let submission = try XCTUnwrap(session.beginSubmission(action: try action([["effect": "none"]]),
            elements: [field], variation: nil))
        await session.executeEffects(submission) { _ in }
        XCTAssertFalse(session.isSubmitting)
        XCTAssertFalse(session.blocksUnknownAction(elements: []), "Acceptance must already be recorded when editing resumes")
        session.setValue(.string("unsent"), for: "answer")
        XCTAssertTrue(session.blocksUnknownAction(elements: []))
        let failedStep = try XCTUnwrap(session.beginSubmission(action: try action([["effect": "open_step", "step": 99]]),
            elements: [field], variation: nil))
        await session.executeEffects(failedStep) { _ in }
        XCTAssertFalse(session.isSubmitting)
        XCTAssertTrue(session.blocksUnknownAction(elements: []), "A failed step must not count as accepted")
        session.setValue(.string("still editable"), for: "answer")
        XCTAssertEqual(session.state["answer"], .string("still editable"))
    }
    func testMultipleOrdinaryTransitionsTransferOneSharedOwnerWithoutPrematureFinish() throws {
        let session = FormSession()
        session.setValue(.string("survives"), for: "text")
        let source = session.currentOwner
        let a = try XCTUnwrap(session.beginTransition(owner: source))
        let b = try XCTUnwrap(session.beginTransition(owner: source))
        session.sourceDismissed(owner: source)
        XCTAssertFalse(session.isFinished)
        XCTAssertFalse(session.completeTransition(a, destination: nil))
        XCTAssertFalse(session.isFinished)
        let destination = UUID()
        XCTAssertTrue(session.completeTransition(b, destination: destination))
        session.sourceDismissed(owner: source)
        XCTAssertFalse(session.isFinished)
        XCTAssertEqual(session.state["text"], .string("survives"))
        session.sourceDismissed(owner: destination)
        XCTAssertTrue(session.isFinished)
        XCTAssertEqual(session.finishReason, .dismiss)
        XCTAssertFalse(session.finish(.submitted))
        XCTAssertEqual(session.finishReason, .dismiss)
    }
    func testFailedTransitionAfterNativeSourceCloseFinishesOnce() throws {
        let session = FormSession()
        let owner = session.currentOwner
        let token = try XCTUnwrap(session.beginTransition(owner: owner))
        session.sourceDismissed(owner: owner)
        XCTAssertFalse(session.isFinished)
        XCTAssertFalse(session.completeTransition(token, destination: nil))
        XCTAssertTrue(session.isFinished)
        XCTAssertFalse(session.completeTransition(token, destination: UUID()))
        XCTAssertFalse(session.finish(.explicitClose))
    }
    func testGraphemesExplicitTrimAndRussianHints() throws {
        for (length, word) in [(1, "символ"), (2, "символа"), (5, "символов"), (11, "символов"), (21, "символ")] {
            let input = try XCTUnwrap(
                element(["type": "text-input", "attributeName": "x", "minLength": length]).formInput)
            XCTAssertEqual(input.minimumHint, "Минимум \(length) \(word)")
        }
        let input = try XCTUnwrap(element(["type": "text-input", "attributeName": "x", "maxLength": 2]).formInput)
        XCTAssertEqual(input.limited("👨‍👩‍👧‍👦éextra"), "👨‍👩‍👧‍👦é")
        XCTAssertEqual(FormInput.trim("\u{FEFF}\u{85} a \u{A0}"), "a")
        XCTAssertEqual(FormInput.trim("\u{200B}"), "\u{200B}")
    }
}

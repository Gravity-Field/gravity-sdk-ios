import XCTest
import UIKit
@testable import GravitySDK

/// An in-app variation that is empty on purpose is a control group: nothing opens, but its
/// showing is counted once, when a window would have opened.
final class EmptyVariationImpressionTests: XCTestCase {
    private static let visible = ["action": "visible_impression"]
    private static let frame: [String: Any] = ["close": NSNull(), "container": ["style": ["backgroundColor": "#ffffffff",
        "cornerRadius": 12, "padding": ["top": 16, "bottom": 16, "left": 16, "right": 16]]]]
    private static let text: [String: Any] = ["elements": [["type": "text", "text": "Hello"]]]

    // Contents as the server sends them; the harness adds the identifier and the events.
    private static let emptyJSON = #""deliveryMethod":"bottom_sheet","contentType":"native","custom":{"json":"{}"}"#
    private static let withoutType = #""deliveryMethod":"","contentType":"native""#
    private static let onlyAction = #""deliveryMethod":"bottom_sheet","contentType":"native","variables":{"onVisibleImpression":{"action":"visible_impression"}},"#
        + #""custom":{"json":"{\n  \"onVisibleImpression\": {\n    \"action\": \"visible_impression\"\n  }\n}"}"#
    private static let drawnByApp = #""deliveryMethod":"modal","contentType":"banner","variables":{"custom":"json","color_name":"blue"},"#
        + #""custom":{"json":"{\r\n  \"custom\": \"json\",\r\n  \"color_name\": \"blue\"\r\n}"}"#

    @MainActor func testServerAnswersOfEmptyVariationsSendOneImpression() async throws {
        for (name, content, event) in [("empty JSON", Self.emptyJSON, false), ("empty JSON", Self.emptyJSON, true),
                                       ("without a type", Self.withoutType, false), ("without a type", Self.withoutType, true),
                                       ("only an action", Self.onlyAction, false)] {
            let harness = try await EmptyVariationHarness()
            defer { harness.close() }
            try harness.answer(content)
            await harness.assertOneImpression("\(name), event=\(event)", event: event)
        }
    }

    @MainActor func testServerAnswerDrawnByTheAppIsStillSkipped() async throws {
        let harness = try await EmptyVariationHarness()
        defer { harness.close() }
        try harness.answer(Self.drawnByApp, selector: "s")
        await harness.assertNextCampaignShown("drawn by the app")
    }

    @MainActor func testContentWithoutVariablesSendsOneImpression() async throws {
        let cases = [
            ("no custom", #""deliveryMethod":"modal""#),
            ("null variables and custom", #""deliveryMethod":"fullscreen","variables":null,"custom":null"#),
            ("no JSON text", #""deliveryMethod":"snackbar","custom":{}"#),
            ("null JSON text", #""deliveryMethod":"modal","custom":{"json":null}"#),
            ("blank JSON text", #""deliveryMethod":"modal","custom":{"json":" \n"}"#),
            ("spaces in empty JSON", #""deliveryMethod":"modal","custom":{"json":" {\r\n\t} "}"#),
            ("no type, empty JSON", #""deliveryMethod":"","placeholderId":null,"custom":{"json":"{}"}"#),
        ]
        for (name, content) in cases {
            let harness = try await EmptyVariationHarness()
            defer { harness.close() }
            try harness.answer(#""contentType":"native","# + content)
            await harness.assertOneImpression(name)
        }
    }

    @MainActor func testVariationWithoutTypeInACampaignWithSelectorIsStillSkipped() async throws {
        for selector in ["s", ""] {
            let harness = try await EmptyVariationHarness()
            defer { harness.close() }
            try harness.answer(Self.withoutType, selector: selector)
            await harness.assertNextCampaignShown("selector '\(selector)'")
        }
    }

    @MainActor func testEveryEmptyShapeSendsOneImpressionWithoutWindow() async throws {
        let shapes: [(String, [String: Any])] = [
            ("{}", [:]),
            ("onVisibleImpression", ["onVisibleImpression": Self.visible]),
            ("styled frame", ["frameUI": Self.frame, "elements": [Any](), "onVisibleImpression": Self.visible]),
            ("null elements", ["elements": NSNull()]),
        ]
        var cases = shapes.map { ($0.0, $0.1, "bottom_sheet", false) }
        cases += ["modal", "fullscreen", "snackbar"].map { ("onVisibleImpression", ["onVisibleImpression": Self.visible], $0, false) }
        cases.append(("onVisibleImpression", ["onVisibleImpression": Self.visible], "bottom_sheet", true))
        for (name, variables, method, event) in cases {
            let label = "\(name), \(method), event=\(event)"
            let harness = try await EmptyVariationHarness()
            defer { harness.close() }
            harness.contents["A"] = [harness.content("A", variables: variables, method: method)]
            await harness.assertOneImpression(label, event: event)
        }
    }

    @MainActor func testOnlyTheImpressionURLIsCalledAndPreparationIsNotAsked() async throws {
        let prepared = TestRequestRecorder<String>()
        let harness = try await EmptyVariationHarness(preparation: InAppPreparation { content, _ in
            prepared.append(content.contentId)
            return nil
        })
        defer { harness.close() }
        harness.contents["A"] = [harness.content("A", variables: ["onImpression": ["action": "impression"],
            "onVisibleImpression": ["action": "copy"], "onClose": ["action": "close"]])]
        await harness.run()
        await harness.deliver()
        XCTAssertEqual(harness.engagements, ["GET /visible/A"])
        XCTAssertEqual(harness.callbacks.values, ["ContentLoadEvent:A"])
        XCTAssertEqual(prepared.values, [])
        XCTAssertEqual(harness.choices, ["A"])
    }

    @MainActor func testImpressionWaitsForTheCampaignDelay() async throws {
        let harness = try await EmptyVariationHarness(delay: 1000)
        defer { harness.close() }
        var early = false
        harness.onWait = { early = early || harness.engagements != [] || harness.sdk.visibleImpressionDelivery.store?.entries.isEmpty == false }
        await harness.run()
        await harness.deliver()
        XCTAssertEqual(harness.waited, 1_000_000_000)
        XCTAssertFalse(early)
        XCTAssertEqual(harness.engagements, ["GET /visible/A"])
    }

    @MainActor func testPendingImpressionProtectsTheCampaignUntilItIsDelivered() async throws {
        let harness = try await EmptyVariationHarness(lower: false)
        defer { harness.close() }
        harness.visibleStatus = 503
        await harness.run()
        let store = try XCTUnwrap(harness.sdk.visibleImpressionDelivery.store)
        await store.waitForPendingWrites()
        let pending = store.entries.map(\.id)
        XCTAssertEqual(pending.count, 1)
        await harness.run()
        await harness.run(event: true)
        await store.waitForPendingWrites()
        XCTAssertEqual(harness.choices, ["A"])
        XCTAssertEqual(store.entries.map(\.id), pending)
        harness.visibleStatus = 200
        await harness.deliver()
        XCTAssertTrue(store.entries.isEmpty)
        await harness.run()
        XCTAssertEqual(harness.choices, ["A", "A"], "After the acknowledgement the server decides")
        await harness.deliver()
    }

    @MainActor func testRejectedImpressionFreesTheCampaign() async throws {
        let harness = try await EmptyVariationHarness(lower: false)
        defer { harness.close() }
        harness.visibleStatus = 400
        await harness.run()
        await harness.deliver()
        XCTAssertEqual(harness.engagements, ["GET /visible/A"])
        XCTAssertTrue(harness.isFree)
    }

    @MainActor func testSimultaneousEntriesSendOneImpression() async throws {
        for second in [false, true] {
            for delay in [0, 1000] {
                let harness = try await EmptyVariationHarness(delay: delay, lower: false)
                defer { harness.close() }
                let entries = [harness.start(event: false), harness.start(event: second)]
                for entry in entries { await entry?.value }
                await harness.deliver()
                XCTAssertEqual(harness.engagements, ["GET /visible/A"], "second event=\(second), delay=\(delay)")
            }
        }
    }

    @MainActor func testInvalidatedEntrySendsNothing() async throws {
        for event in [false, true] {
            for reason in ["lock", "user", "screen", "newer", "stale"] {
                let harness = try await EmptyVariationHarness(delay: 1000)
                defer { harness.close() }
                harness.onWait = {
                    switch reason {
                    case "lock": harness.sdk.lockPresentation()
                    case "user": harness.sdk.setUser(userId: "replacement", sessionId: "replacement")
                    case "screen": harness.window.rootViewController = UIViewController()
                    case "newer": harness.sdk.trackViewTask(pageContext: .init(type: .other, data: [], location: "/newer"), viewController: harness.host)?.cancel()
                    default: harness.age = 60
                    }
                }
                await harness.run(event: event)
                await harness.assertNothingSent("event=\(event), \(reason)")
                XCTAssertEqual(harness.choices, ["A"], "event=\(event), \(reason)")
            }
        }
    }

    @MainActor func testLockSetBeforeTheEntrySendsNothing() async throws {
        let harness = try await EmptyVariationHarness()
        defer { harness.close() }
        harness.sdk.lockPresentation()
        await harness.run()
        await harness.assertNothingSent("locked")
        harness.sdk.unlockPresentation()
        await harness.run()
        await harness.deliver()
        XCTAssertEqual(harness.engagements, ["GET /visible/A"])
    }

    @MainActor func testInactiveAppKeepsTheCampaignForTheNextEntry() async throws {
        for (app, scene) in [(false, false), (false, true), (true, false)] {
            let harness = try await EmptyVariationHarness()
            defer { harness.close() }
            harness.sdk.windowActivity = { _ in (app, scene) }
            await harness.run()
            await harness.assertNothingSent("app=\(app), scene=\(scene)")
            XCTAssertEqual(harness.choices, ["A"], "Another campaign must not take the place of the empty one")
            harness.sdk.windowActivity = { _ in (true, true) }
            await harness.run(event: true)
            await harness.deliver()
            XCTAssertEqual(harness.engagements, ["GET /visible/A"])
        }
    }

    @MainActor func testOpenInAppBlocksTheImpressionAsItBlocksAWindow() async throws {
        for (open, method, sends) in [(DeliveryMethod.modal, "bottom_sheet", false), (.modal, "snackbar", false),
                                      (.snackBar, "snackbar", false), (.snackBar, "bottom_sheet", true),
                                      (.modal, "", false), (.snackBar, "", true)] {
            let label = "\(open) then \(method)"
            let harness = try await EmptyVariationHarness(lower: false)
            defer { harness.close() }
            harness.contents["A"] = [harness.content("A", variables: method.isEmpty ? nil : [String: Any](), method: method)]
            let shown = harness.sdk.registerInApp(CampaignContent(contentId: "open", deliveryMethod: open, contentType: "native", step: nil),
                Campaign(), performDismiss: { $0(true) })
            await harness.run()
            if sends {
                await harness.deliver()
                XCTAssertEqual(harness.engagements, ["GET /visible/A"], label)
            } else {
                await harness.assertNothingSent(label)
            }
            shown.close()
        }
    }

    @MainActor func testOpenTooltipBlocksTheImpressionAsItBlocksAModal() async throws {
        for method in ["modal", ""] {
            let harness = try await EmptyVariationHarness(lower: false)
            defer { harness.close() }
            harness.contents["A"] = [harness.content("A", variables: nil, method: method)]
            let scope = TooltipPresentationScope(gate: harness.sdk.presentationGate, contentId: "tooltip", valid: { true }), id = UUID()
            scope.attach(id)
            harness.sdk.tooltipAttached(InAppPresentation(performDismiss: { $0(true) }) { _ in },
                content: CampaignContent(contentId: "tooltip", deliveryMethod: .tooltip, contentType: "native", step: nil), scope: scope)
            await harness.run()
            await harness.assertNothingSent("tooltip then '\(method)'")
            scope.detach(id)
            await harness.run()
            await harness.deliver()
            XCTAssertEqual(harness.engagements, ["GET /visible/A"], "closed tooltip then '\(method)'")
        }
    }

    @MainActor func testControllerPresentedByTheAppBlocksTheImpression() async throws {
        let harness = try await EmptyVariationHarness(lower: false)
        defer { harness.close() }
        harness.host.present(UIViewController(), animated: false)
        await harness.run()
        await harness.assertNothingSent("host dialog")
    }

    @MainActor func testOtherContentWithoutElementsIsStillSkippedForTheNextCampaign() async throws {
        typealias Change = (inout [String: Any]) -> Void
        func variables(_ value: Any?) -> Change { { $0["variables"] = value } }
        func background(_ image: Any) -> Change {
            variables(["frameUI": ["container": ["style": ["backgroundImage": image]]], "elements": [Any]()])
        }
        /// Content without variables, with the given delivery method and other fields.
        func bare(_ method: Any?, _ fields: [String: Any] = [:]) -> Change {
            { $0["variables"] = nil; $0["deliveryMethod"] = method; $0.merge(fields) { $1 } }
        }
        let cases: [(String, Change)] = [
            ("unknown element types only", variables(["elements": [["type": "future-element"]]])),
            ("null element", variables(["elements": [NSNull()]])),
            ("products container without products", variables(["elements": [["type": "productsContainer"]]])),
            ("elements of a wrong type", variables(["elements": "broken"])),
            ("variables of a wrong type", variables("{}")),
            ("variables of a wrong type, no type", { $0["variables"] = [Any](); $0["deliveryMethod"] = "" }),
            ("no type with variables", { $0["deliveryMethod"] = "" }),
            ("no type with a placeholder", bare("", ["placeholderId": "p"])),
            ("no type with a placeholder of a wrong type", bare("", ["placeholderId": 1])),
            ("no type with JSON", bare("", ["custom": ["json": "{\"a\":1}"]])),
            ("blank delivery method without variables", bare(" ")),
            ("unknown delivery method without variables", bare("future-method")),
            ("null delivery method without variables", bare(NSNull())),
            ("no delivery method without variables", bare(nil)),
            ("inline without variables", bare("inline")),
            ("tooltip without variables", bare("tooltip")),
            ("JSON with a key", bare("bottom_sheet", ["custom": ["json": "{\"a\":1}"]])),
            ("broken JSON", bare("bottom_sheet", ["custom": ["json": "broken"]])),
            ("JSON array", bare("bottom_sheet", ["custom": ["json": "[]"]])),
            ("JSON of a wrong type", bare("bottom_sheet", ["custom": ["json": [String: Any]()]])),
            ("custom of a wrong type", bare("bottom_sheet", ["custom": "{}"])),
            ("no impression URL without variables", bare("bottom_sheet", ["events": [Any]()])),
            ("products without variables", bare("bottom_sheet", ["products": ["strategyId": "s", "fallback": false, "slots": [Any]()] as [String: Any]])),
            ("unknown key", variables(["onVisibleImpression": Self.visible, "title": "Drawn by the app"])),
            ("background image without height", background("http://127.0.0.1/picture")),
            ("background image of a wrong type", background(["url": "http://127.0.0.1/picture"])),
            ("frame of a wrong type", variables(["tooltipConfig": [String: Any](), "frameUI": "broken", "elements": [Any]()])),
            ("no events", { $0["events"] = nil }),
            ("no impression URL", { $0["events"] = [["type": "visible_impression", "urls": [String]()]] }),
            ("blank impression URL", { $0["events"] = [["type": "visible_impression", "urls": [" "]]] }),
            ("another event only", { $0["events"] = [["type": "impression", "urls": ["http://127.0.0.1/impression"]]] }),
            ("no delivery method", { $0["deliveryMethod"] = nil }),
            ("inline", { $0["deliveryMethod"] = "inline" }),
            ("tooltip", { $0["deliveryMethod"] = "tooltip" }),
            ("json", { $0["deliveryMethod"] = "json" }),
            ("not a root", { $0["step"] = 1 }),
            ("products", { $0["products"] = ["strategyId": "s", "fallback": false,
                "slots": [["item": [String: Any](), "fallback": false, "strId": 1]]] }),
            ("products without slots", { $0["products"] = ["strategyId": "s", "fallback": false, "slots": [Any]()] as [String: Any] }),
            ("items", { $0["items"] = [["id": "item"]] }),
        ]
        for (name, change) in cases {
            let harness = try await EmptyVariationHarness()
            defer { harness.close() }
            var content = harness.content("A", variables: [String: Any]())
            change(&content)
            harness.contents["A"] = [content]
            await harness.assertNextCampaignShown(name)
        }
        // The empty root is not the only content of the variation.
        for (name, variables) in [("later step", Self.text), ("damaged later step", ["elements": "broken"])] {
            let harness = try await EmptyVariationHarness()
            defer { harness.close() }
            var step = harness.content("A-step", variables: variables)
            step["step"] = 1
            harness.contents["A"]?.append(step)
            await harness.assertNextCampaignShown(name)
        }
    }

    @MainActor func testEmptyVariationIsNotReplacedByALaterOne() async throws {
        let harness = try await EmptyVariationHarness(lower: false)
        defer { harness.close() }
        harness.later["A"] = [harness.content("A2", variables: Self.text, method: "modal")]
        await harness.run()
        await harness.deliver()
        XCTAssertEqual(harness.engagements, ["GET /visible/A"])
        XCTAssertFalse(harness.hasWindow)
    }

    @MainActor func testOnlyTheFirstVariationCanBeEmptyOnPurpose() async throws {
        let harness = try await EmptyVariationHarness()
        defer { harness.close() }
        harness.contents["A"] = [harness.content("A", variables: ["elements": [["type": "future-element"]]])]
        harness.later["A"] = [harness.content("A2", variables: [String: Any]())]
        await harness.assertNextCampaignShown("second variation")
    }

    @MainActor func testTextContentStillSendsOneImpressionFromItsWindow() async throws {
        let harness = try await EmptyVariationHarness()
        defer { harness.close() }
        harness.contents["A"] = [harness.content("A", variables: Self.text, method: "modal")]
        await harness.run()
        await harness.assertNothingSent("before the first frame", isFree: false)
        let modal = try XCTUnwrap(harness.modal)
        modal.impressionSession.confirmFrame(isActive: true)
        modal.impressionSession.confirmFrame(isActive: true)
        await harness.deliver()
        XCTAssertEqual(harness.engagements, ["GET /visible/A"])
        XCTAssertEqual(harness.callbacks.values.filter { $0 == "ContentVisibleImpressionEvent:A" }.count, 1)
        XCTAssertEqual(harness.choices, ["A"])
    }
}

@MainActor private final class EmptyVariationHarness {
    let fixture = TemporarySDKFixture()
    let server: RecordingServer
    let sdk: GravitySDK
    let callbacks = TestRequestRecorder<String>()
    let host = UIViewController()
    let window = UIWindow(frame: UIScreen.main.bounds)
    /// Contents of the first and of a second variation of a campaign.
    var contents: [String: [[String: Any]]] { get { answers.contents } set { answers.contents = newValue } }
    var later: [String: [[String: Any]]] { get { answers.later } set { answers.later = newValue } }
    /// The whole campaign A as the server sends it, instead of `contents`.
    func answer(_ content: String, selector: String? = nil) throws {
        let events = ["visible_impression", "click", "follow_url", "follow_deeplink", "request_push"].map {
            #"{"type":"\#($0)","urls":["\#(server.url)/\#($0 == "visible_impression" ? "visible" : "click")/A"]}"#
        }.joined(separator: ",")
        let campaign = #"{\#(selector.map { #""selector":"\#($0)","# } ?? "")"payload":[{"campaignId":"A","experienceId":"e","variationId":"v","decisionId":"d","testId":"t","#
            + #""contents":[{"contentId":"A",\#(content),"events":[\#(events)]}]}]}"#
        answers.campaign = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(campaign.utf8)) as? [String: Any])
    }
    var visibleStatus: Int { get { answers.visibleStatus } set { answers.visibleStatus = newValue } }
    /// Added to the age of the content.
    var age: TimeInterval { get { answers.age } set { answers.age = newValue } }
    var onWait: () -> Void = {}
    private(set) var waited: UInt64 = 0
    private let answers = Answers()
    private let campaigns: [[String: Any]]
    private let page = PageContext(type: .other, data: [], location: "/empty-variation")

    /// Read on the server queue and written by the test.
    private final class Answers: @unchecked Sendable {
        private let lock = NSLock()
        private var state: (contents: [String: [[String: Any]]], later: [String: [[String: Any]]], campaign: [String: Any]?, status: Int, age: TimeInterval) = ([:], [:], nil, 200, 0)
        private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
        var contents: [String: [[String: Any]]] { get { locked { state.contents } } set { locked { state.contents = newValue } } }
        var later: [String: [[String: Any]]] { get { locked { state.later } } set { locked { state.later = newValue } } }
        var campaign: [String: Any]? { get { locked { state.campaign } } set { locked { state.campaign = newValue } } }
        var visibleStatus: Int { get { locked { state.status } } set { locked { state.status = newValue } } }
        var age: TimeInterval { get { locked { state.age } } set { locked { state.age = newValue } } }
    }

    /// Campaign A is an empty bottom sheet; B, of a lower priority, is a modal with a text.
    init(delay: Int = 0, lower: Bool = true, preparation: InAppPreparation? = nil) async throws {
        campaigns = [["campaignId": "A", "priority": 2, "delayTime": delay]] + (lower ? [["campaignId": "B", "priority": 1]] : [])
        server = try RecordingServer(); try await server.start()
        sdk = GravitySDK(apiKey: fixture.apiKey, section: fixture.section, gravityEventCallback: { [callbacks] event in
            switch event {
            case let event as ContentLoadEvent: callbacks.append("ContentLoadEvent:" + event.content.contentId)
            case let event as ContentImpressionEvent: callbacks.append("ContentImpressionEvent:" + event.content.contentId)
            case let event as ContentVisibleImpressionEvent: callbacks.append("ContentVisibleImpressionEvent:" + event.content.contentId)
            case let event as ContentCloseEvent: callbacks.append("ContentCloseEvent:" + event.content.contentId)
            default: callbacks.append(String(describing: type(of: event)))
            }
        }, productViewBuilder: nil, productFilter: nil, uiSettings: nil, inAppPreparation: preparation,
            visibleImpressionStore: VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("queue.json")),
            presentationTiming: PresentationTiming(now: { [answers] in ProcessInfo.processInfo.systemUptime + answers.age }))
        sdk.proxyUrl = server.url
        fixture.initialize(sdk)
        await GravitySDK.waitForDeliveryTransitionForTests()
        sdk.setUser(userId: "local", sessionId: "session")
        sdk.windowActivity = { _ in (true, true) }
        sdk.campaignDelayTiming = CampaignDelayTiming(now: { [unowned self] in self.waited }, sleep: { [unowned self] interval in
            await MainActor.run { self.waited += interval; self.onWait() }
        })
        contents = ["A": [content("A", variables: [String: Any]())],
            "B": [content("B", variables: ["elements": [["type": "text", "text": "B"]]], method: "modal")]]
        server.setResponseHandler { [answers, campaigns] request in
            if request.path == "/visit" || request.path == "/event" { return .init(json: ["campaigns": campaigns]) }
            guard request.path == "/choose" else { return .init(json: [:], status: answers.visibleStatus) }
            let id = (request.body["data"] as? [[String: Any]])?.first?["campaignId"] as? String ?? "invalid"
            if id == "A", let campaign = answers.campaign { return .init(json: ["data": [campaign]]) }
            let variations = [answers.contents[id], answers.later[id]].compactMap { $0 }.enumerated().map { index, contents in
                ["campaignId": id, "experienceId": "e", "variationId": "v\(index)", "decisionId": "d", "contents": contents] as [String: Any]
            }
            return .init(json: ["data": [["payload": variations]]])
        }
        window.rootViewController = host; window.makeKeyAndVisible()
    }

    func content(_ id: String, variables: Any?, method: String = "bottom_sheet") -> [String: Any] {
        var result: [String: Any] = ["contentId": id, "deliveryMethod": method, "contentType": "native", "events": [
            ["type": "impression", "urls": [server.url + "/impression/" + id]],
            ["type": "visible_impression", "urls": [server.url + "/visible/" + id]],
            ["type": "copy", "urls": [server.url + "/copy/" + id]],
            ["type": "close", "urls": [server.url + "/close/" + id]]]]
        result["variables"] = variables
        return result
    }

    func start(event: Bool) -> Task<Void, Never>? {
        event ? sdk.triggerEventTask(events: [], pageContext: page, viewController: host)
            : sdk.trackViewTask(pageContext: page, viewController: host)
    }
    func run(event: Bool = false) async { await start(event: event)?.value }

    /// Waits until the queue has nothing to send and the host callbacks have run.
    func deliver() async {
        let store = sdk.visibleImpressionDelivery.store
        await store?.waitForPendingWrites()
        for _ in 0..<5 where store?.entries.isEmpty == false { await sdk.visibleImpressionDelivery.resumePending() }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }

    /// A saved impression is either still in the queue or already received by the server.
    func assertNothingSent(_ label: String, isFree free: Bool = true, line: UInt = #line) async {
        await sdk.visibleImpressionDelivery.store?.waitForPendingWrites()
        XCTAssertEqual(sdk.visibleImpressionDelivery.store?.entries.count, 0, label, line: line)
        XCTAssertFalse(engagements.contains("GET /visible/A") || engagements.contains("GET /visible/A2"), label, line: line)
        if free { XCTAssertTrue(isFree, "Reservation is released: " + label, line: line) }
    }

    /// The only impression, without a window; the opportunity is used.
    func assertOneImpression(_ label: String, event: Bool = false, line: UInt = #line) async {
        await run(event: event)
        await deliver()
        XCTAssertEqual(engagements, ["GET /visible/A"], label, line: line)
        XCTAssertEqual(choices, ["A"], label, line: line)
        XCTAssertFalse(hasWindow, label, line: line)
        XCTAssertEqual(callbacks.values, ["ContentLoadEvent:A"], label, line: line)
    }

    func assertNextCampaignShown(_ label: String, line: UInt = #line) async {
        await run()
        XCTAssertEqual(choices, ["A", "B"], label, line: line)
        XCTAssertEqual(modal?.content.contentId, "B", label, line: line)
        await assertNothingSent(label, line: line)
    }

    var isFree: Bool {
        guard let reservation = sdk.presentationGate.reserve(campaignId: "A", request: sdk.presentationGate.passiveRequest()) else { return false }
        sdk.presentationGate.cancel(reservation)
        return true
    }
    var choices: [String] {
        server.recorded.filter { $0.path == "/choose" }.compactMap {
            ($0.body["data"] as? [[String: Any]])?.first?["campaignId"] as? String
        }
    }
    var engagements: [String] {
        server.recorded.filter { !["/visit", "/event", "/choose"].contains($0.path) }.map { $0.method + " " + $0.path }
    }
    var hasWindow: Bool { host.presentedViewController != nil || !host.children.isEmpty }
    var modal: GravityModalContent? { (host.presentedViewController as? InAppHostingController<GravityModalContent>)?.rootView }

    func close() {
        host.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil
        sdk.campaignDelayTiming = CampaignDelayTiming()
        onWait = {}
        server.stop()
    }
}

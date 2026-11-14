import XCTest
@testable import GravitySDK

/// Runs the frozen choose vectors against the production planner, demux,
/// pending batcher and HTTP executor. Native-unrepresentable JSON is tested at
/// the canonical encoder boundary rather than coerced into native strings.
final class SharedChooseFixturesTests: XCTestCase {
    private var savedUID: String?
    override func setUp() { super.setUp(); savedUID = UserDefaults.standard.string(forKey: "gravity_user_id") }
    override func tearDown() { UserDefaults.standard.set(savedUID, forKey: "gravity_user_id"); super.tearDown() }
    private typealias Object = [String: Any]
    private var fixture: Object { get throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "choose", withExtension: "json"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? Object)
    } }
    private func vector(_ id: Int) throws -> Object {
        let name = String(format: "CHOOSE-%03d", id)
        return try XCTUnwrap((try fixture["vectors"] as? [Object])?.first { $0["id"] as? String == name })
    }
    private func input(_ id: Int) throws -> Object { try XCTUnwrap(vector(id)["input"] as? Object) }
    private func expected(_ id: Int) throws -> Object { try XCTUnwrap(vector(id)["expectedOutcome"] as? Object) }
    private func decode<T: Decodable>(_ type: T.Type, _ value: Any) throws -> T {
        try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: value))
    }
    private func equalJSON(_ actual: Any, _ expected: Any, _ message: String) throws {
        XCTAssertEqual(try JSONSerialization.data(withJSONObject: actual, options: [.sortedKeys, .fragmentsAllowed]),
                       try JSONSerialization.data(withJSONObject: expected, options: [.sortedKeys, .fragmentsAllowed]), message)
    }

    func testFixtureKeysAndStableWavePartitioning() throws {
        // A-004 object insertion order, all envelope/dedup discriminators.
        let ordered = try input(3)["requests"] as! [Object]
        let left: JSONValue = try decode(JSONValue.self, ordered[0]["context_patch"]!)
        let right: JSONValue = try decode(JSONValue.self, ordered[1]["context_patch"]!)
        XCTAssertEqual(try ChooseBatchRequest.canonical(left), try ChooseBatchRequest.canonical(right))
        for id in [19, 20] {
            let requests = try input(id)["requests"] as! [Object]
            let items = try requests.map { try makeItem($0) }
            let waves = ChooseBatchRequest.waves(items)
            let identifiers = waves.map { $0.map { items[$0].identifier } }
            if let expected = try expected(id)["post_data_identifiers"] { try equalJSON(identifiers, expected, "CHOOSE-\(id)") }
            XCTAssertEqual(waves.count, 2)
        }
    }

    func testSharedResponseVectorsUseActualDemultiplexer() throws {
        for id in [5, 22, 23, 24, 25, 38, 39] {
            let value = try input(id)
            let requests = value["requests"] as! [Object]
            let raw = value["response"] as! Object
            let response = try fixtureResponse(raw)
            let results = ChooseBatchRequest.demultiplex(response, items: try requests.map(makeItem))
            let expect = try expected(id)
            for (request, result) in zip(requests, results) {
                let name = request["request_id"] as! String
                if let campaigns = (expect["campaign_ids_by_request"] as? Object)?[name] {
                    try equalJSON(result.data.flatMap { $0.payload.map(\.campaignId) }, campaigns, "CHOOSE-\(id):\(name)")
                }
                if let entry = (expect["matched_response_entry_by_request"] as? [String: Int])?[name] {
                    let original = response.data[entry]
                    XCTAssertEqual(result.data.first?.selector, original.selector)
                    XCTAssertEqual(result.data.first?.payload.map(\.campaignId), original.payload.map(\.campaignId))
                }
                if let rawData = (expect["response_data_by_request"] as? Object)?[name] {
                    let original = try fixtureResponse(["data": rawData]).data
                    XCTAssertEqual(result.data.map(\.selector), original.map(\.selector))
                    XCTAssertEqual(result.data.flatMap { $0.payload.map(\.campaignId) }, original.flatMap { $0.payload.map(\.campaignId) })
                }
                XCTAssertEqual(result.user?.uid, response.user?.uid)
                XCTAssertEqual(result.user?.ses, response.user?.ses)
            }
        }
    }

    func testSharedSampleAndItemSettingsOnActualWire() async throws {
        let sample = try (fixture["samples"] as! [Object])[0]
        var request = sample["request"] as! Object
        // copy-18 is outside this round: keep main's userAgent wire key.
        // Remove this harness-only mapping if copy-18 adopts the shared ua key.
        var device = request["device"] as! Object
        device["userAgent"] = device.removeValue(forKey: "ua")
        request["device"] = device
        let server = try RecordingServer()
        try await server.start()
        // The batch reads its route from the process configuration when it sends.
        let configurationScope = TemporarySDKFixture()
        defer { withExtendedLifetime(configurationScope) {} }
        SdkConfiguration.shared.update { $0.proxyUrl = server.url }
        defer { server.stop() }
        server.setResponseHandler { _ in .init(json: sample["response"] as! Object) }
        let repo = GravityRepository(urlSession: .shared)
        let bodyItems = request["data"] as! [Object]
        let owner = try await repo.sessionManager.beginRequest(customUser: nil, generation: repo.sessionManager.generation)
        try repo.sessionManager.accept(User(uid: "u", ses: "s"), for: owner)
        repo.sessionManager.finish(owner)
        let inputs = try bodyItems.map { item -> ChooseBatchRequest in
            let settings = try decode(ContentSettings.self, item["option"]!)
            return ChooseBatchRequest(item: .init(selector: item["selector"] as? String, campaignId: item["campaignId"] as? String,
                option: settings, rules: item["rules"].map { try! decode([RtRule].self, $0) }),
                envelope: .init(configuration: .init(section: "fixture-section", apiKey: "fixture-key"),
                    ctx: try decode(PageContext.self, request["ctx"]!), options: try decode(Options.self, request["options"]!),
                    user: User(uid: "u", ses: "s"), isSessionUser: true),
                snapshot: repo.sessionManager.snapshot(customUser: nil), customUser: nil,
                device: try decode(Device.self, request["device"]!))
        }
        let results = try await repo.executeChooseBatch(inputs.map { .init(input: $0, isActive: { true }, ifActive: { $0() }) })
        XCTAssertEqual(results[0].data.first?.payload.first?.campaignId, "camp-hero")
        XCTAssertEqual(results[1].data.first?.payload.first?.campaignId, "007")
        let post = try XCTUnwrap(server.recorded.first)
        XCTAssertEqual(post.headers["authorization"], "Bearer fixture-key")
        try equalJSON(post.body, request, "CHOOSE-SAMPLE-001 full envelope")
    }


    func testSharedSchedulingWireAndEpochVectors() async throws {
        for id in [1, 2, 4, 5, 19, 20, 21, 22, 23, 24, 25, 27, 29, 30, 31, 32, 34, 35, 40, 42, 43, 44, 45, 46] {
            try await runWireVector(id)
        }
    }

    private func runWireVector(_ id: Int) async throws {
        let value = try input(id)
        let expect = try expected(id)
        let defaults = try fixture["defaults"] as! Object
        let requests = value["requests"] as! [Object]
        let server = try RecordingServer()
        try await server.start()
        // The batch reads its route from the process configuration when it sends.
        let configurationScope = TemporarySDKFixture()
        defer { withExtendedLifetime(configurationScope) {} }
        SdkConfiguration.shared.update { $0.proxyUrl = server.url }
        defer { server.stop() }
        let response = (value["response"] ?? value["first_response"] ?? value["http_body"]) as? Object
            ?? ["user": ["uid": "server-uid", "ses": "server-ses"], "data": []]
        server.setResponseHandler { _ in .init(json: response, status: value["http_status"] as? Int ?? 200) }
        let repo = GravityRepository(urlSession: .shared)
        try repo.sessionManager.resetUser()
        let cold = value["session"] as? String == "cold"
        if !cold {
            let lease = try await repo.sessionManager.beginRequest(customUser: nil, generation: repo.sessionManager.generation)
            try repo.sessionManager.accept(User(uid: "u", ses: "s"), for: lease)
            repo.sessionManager.finish(lease)
        }
        let clock = BatchClock()
        let batcher = PendingChooseBatcher<ChooseBatchRequest, ContentResponse>(schedule: clock.schedule, execute: repo.executeChooseBatch)
        let done = expectation(description: "CHOOSE-\(id) completes every waiter once")
        done.expectedFulfillmentCount = requests.count
        let completions = BatchRecord<(String, Result<ContentResponse, Error>)>()
        var ids = [String: UUID]()
        var time = 0
        for request in requests {
            let at = request["at_ms"] as? Int ?? 0
            if at > time { clock.advance(at - time); time = at }
            if id == 42, request["generation"] as? Int == 2 { repo.sessionManager.invalidate() }
            let name = request["request_id"] as! String
            let uuid = UUID()
            ids[name] = uuid
            let isSession = request["is_session_user"] as? Bool ?? true
            let explicitUser: User? = try (request["user"] as? Object).map { try decode(User.self, $0) }
            let snapshot = repo.sessionManager.snapshot(customUser: isSession ? nil : explicitUser)
            var context = defaults["context"] as! Object
            for (key, item) in request["context_patch"] as? Object ?? [:] { context[key] = item }
            if let mixed = request["mixed_context"] as? Object {
                for (key, item) in mixed { context[key] = item }
            }
            let input = ChooseBatchRequest(item: try makeItem(request),
                envelope: .init(configuration: .init(section: "fixture-section", apiKey: "fixture-key"),
                    ctx: try decode(PageContext.self, context), options: try decode(Options.self, request["options"] ?? defaults["options"]!),
                    user: snapshot.user, isSessionUser: isSession),
                snapshot: snapshot, customUser: isSession ? nil : explicitUser,
                device: Device(userAgent: "fixture-ua", id: "fixture-device", permission: nil, tracking: nil))
            if expect["cold_snapshot_keyed"] as? Bool == true {
                XCTAssertNil(input.envelope.user.uid)
                XCTAssertNil(input.envelope.user.ses)
                let key = try JSONSerialization.jsonObject(with: Data(input.dedupKey.utf8)) as! Object
                let keyedUser = (key["envelope"] as! Object)["user"] as! Object
                XCTAssertTrue(keyedUser.isEmpty)
            }
            let purpose = request["purpose"] as? String ?? ""
            batcher.enqueue(id: uuid, input: input, key: try input.dedupKey, group: try input.groupKey,
                            presentation: ["presentation", "automatic_campaign_fetch", "fetchAnchorContent"].contains(purpose)) { result in
                completions.append((name, result)); done.fulfill()
            }
        }
        for action in value["actions"] as? [Object] ?? [] {
            switch action["operation"] as? String {
            case "internal_resetSession": try repo.sessionManager.resetUser()
            case "public_resetUser": batcher.invalidatePresentations(); try repo.sessionManager.resetUser()
            case "batcher_clear": batcher.clear()
            case "cancel_waiter": batcher.cancel(try XCTUnwrap(ids[action["request_id"] as! String]))
            case "initialize": batcher.dispose()
            default: XCTFail("unhandled fixture action CHOOSE-\(id)")
            }
        }
        if id == 1 {
            if time < 9 { clock.advance(9 - time); time = 9 }
            XCTAssertTrue(server.recorded.isEmpty, "CHOOSE-001 at 9ms")
            XCTAssertEqual(clock.deadlines, [10])
        }
        let checkColdParking = expect["second_post_waits_for_first_response"] as? Bool == true
        if checkColdParking { server.holdNextResponse() }
        clock.advance(10 - time)
        if checkColdParking {
            _ = await server.waitFor(1)
            let deadline = Date().addingTimeInterval(3)
            while repo.sessionManager.parkedRequestCount == 0, Date() < deadline { await Task.yield() }
            XCTAssertEqual(repo.sessionManager.parkedRequestCount, 1)
            XCTAssertEqual(server.recorded.count, 1)
            server.releaseHeldResponses()
        }
        await fulfillment(of: [done], timeout: 3)
        XCTAssertEqual(completions.values.count, requests.count, "CHOOSE-\(id)")
        let posts = server.recorded
        if let count = expect["post_count"] as? Int { XCTAssertEqual(posts.count, count, "CHOOSE-\(id)") }
        if let old = expect["posts_under_old_identity"] as? Int, let new = expect["posts_under_new_identity"] as? Int {
            XCTAssertEqual(posts.count, old + new, "CHOOSE-\(id)")
        }
        if id == 1 { XCTAssertEqual(posts.count, expect["post_count_at_10ms"] as? Int) }
        if let expectedIdentifiers = expect["post_data_identifiers"] as? [[String]] {
            let actual = posts.map { post in
                (post.body["data"] as? [Object] ?? []).map { item in
                    (item["selector"] as? String).map { "sel:" + $0 } ?? "cid:" + (item["campaignId"] as? String ?? "")
                }
            }
            XCTAssertEqual(actual.sorted { $0.joined() < $1.joined() }, expectedIdentifiers.sorted { $0.joined() < $1.joined() }, "CHOOSE-\(id)")
        }
        if let data = expect["data"] { try equalJSON(posts.first!.body["data"]!, data, "CHOOSE-\(id)") }
        for (name, result) in completions.values {
            if let expectedFailures = (expect["failure_requests"] ?? expect["cancelled_requests"] ?? expect["invalidated_requests"]) as? [String], expectedFailures.contains(name) {
                if case .success = result { XCTFail("CHOOSE-\(id): \(name) must fail") }
            } else {
                let response = try result.get()
                if let campaigns = (expect["campaign_ids_by_request"] as? Object)?[name] {
                    try equalJSON(response.data.flatMap { $0.payload.map(\.campaignId) }, campaigns, "CHOOSE-\(id):\(name)")
                }
                if let users = expect["user_by_request"] as? [String: Object], let user = users[name] {
                    XCTAssertEqual(response.user?.uid, user["uid"] as? String)
                    XCTAssertEqual(response.user?.ses, user["ses"] as? String)
                }
            }
        }
        if let secondUser = expect["second_post_user"] as? Object, posts.count > 1 {
            try equalJSON(posts[1].body["user"]!, secondUser, "CHOOSE-\(id)")
        }
        if expect["identity_adopted"] as? Bool == false || id == 30 {
            XCTAssertEqual(repo.sessionManager.cachedUser(customUser: nil).uid, (cold || [30, 34, 40, 45, 46].contains(id)) ? nil : "u", "CHOOSE-\(id)")
            XCTAssertEqual(repo.sessionManager.cachedUser(customUser: nil).ses, (cold || [30, 34, 40, 45, 46].contains(id)) ? nil : "s", "CHOOSE-\(id)")
        }
        if let names = expect["same_result_requests"] as? [String] {
            let results = try names.map { name in try XCTUnwrap(completions.values.first { $0.0 == name }).1.get() }
            for result in results.dropFirst() {
                XCTAssertEqual(result.data.map(\.selector), results[0].data.map(\.selector))
                XCTAssertEqual(result.data.flatMap { $0.payload.map(\.campaignId) }, results[0].data.flatMap { $0.payload.map(\.campaignId) })
                XCTAssertEqual(try ChooseBatchRequest.canonical(result.user), try ChooseBatchRequest.canonical(results[0].user))
            }
        }
        if expect["postUsesCapturedIdentity"] as? Bool == true || id == 40 {
            try equalJSON(posts.first!.body["user"]!, defaults["user"]!, "CHOOSE-\(id) captured warm identity")
        }
        if let pending = expect["pending_count"] as? Int { XCTAssertEqual(batcher.pendingCount, pending) }
        if expect["request_a_resolves_content"] as? Bool == true {
            XCTAssertNotNil(try completions.values.first!.1.get().data.first)
        }
        if id == 42 { XCTAssertEqual(repo.sessionManager.cachedUser(customUser: nil).uid, "fresh") }
        XCTAssertFalse(batcher.isActive, "CHOOSE-\(id)")
    }

    func testSharedExactIdentifierStringsInSingleAndMergedRequests() async throws {
        let fixture = TemporarySDKFixture()
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let sdk = fixture.initialize(repository: repo)
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let page = PageContext(type: .other, data: [], location: "/fixture-identifiers")
        for id in 6...17 {
            let input = try self.input(id)
            let expect = try expected(id)
            let value = input["identifier_value"] as! String
            server.reset()
            _ = try await runControlledChoose(repo, clock) { await sdk.getContentBySelector(selector: value, pageContext: page) }
            _ = try await runControlledChoose(repo, clock) { await sdk.getContentByCampaignId(value, page) }
            _ = await sdk.getContentByGroupSelector(groupSelector: value, pageContext: page)
            async let selector = sdk.getContentBySelector(selector: value, pageContext: page)
            async let campaign = sdk.getContentByCampaignId(value, page)
            try await awaitChooseWaiters(repo, 2)
            clock.advance(10)
            _ = await (selector, campaign)
            XCTAssertEqual(server.recorded.count, 4, "CHOOSE-\(id)")
            let items = server.recorded.flatMap { $0.body["data"] as? [Object] ?? [] }
            XCTAssertEqual(items.count, 5)
            for item in items {
                let actual = item["selector"] ?? item["campaignId"] ?? item["group"]
                XCTAssertEqual(actual as? String, expect["wire_value"] as? String, "CHOOSE-\(id)")
            }
        }
    }

    func testSharedClearDuringExecutionAndFollowingFlush() async throws {
        for id in [33, 37] {
            let value = try input(id)
            let expect = try expected(id)
            let clock = BatchClock()
            let started = expectation(description: "CHOOSE-\(id) first executor")
            let firstCompleted = expectation(description: "CHOOSE-\(id) first completed")
            let allCompleted = expectation(description: "CHOOSE-\(id) all completed")
            let operations = value["operations"] as! [Object]
            allCompleted.expectedFulfillmentCount = operations.filter { $0["op"] as? String == "schedule" }.count
            let release = BatchSignal()
            let posts = BatchRecord<[String]>()
            let outcomes = BatchRecord<(String, Bool)>()
            let batcher = PendingChooseBatcher<String, String>(schedule: clock.schedule) { work in
                posts.append(work.map { "sel:" + $0.input })
                if work[0].input == "a" { started.fulfill(); await release.wait() }
                return work.map(\.input)
            }
            for operation in operations {
                switch operation["op"] as! String {
                case "schedule":
                    let name = operation["id"] as! String
                    batcher.enqueue(id: UUID(), input: name, key: name, group: "g", presentation: false) { result in
                        outcomes.append((name, (try? result.get()) != nil))
                        if name == "a" { firstCompleted.fulfill() }
                        allCompleted.fulfill()
                    }
                case "advance_ms": clock.advance(operation["value"] as! Int)
                case "hold_executor": await fulfillment(of: [started], timeout: 2)
                case "clear": batcher.clear()
                case "assert_active": XCTAssertEqual(batcher.isActive, operation["value"] as? Bool)
                case "release_executor": await release.open(); await fulfillment(of: [firstCompleted], timeout: 2)
                case "assert_post_count": XCTAssertEqual(posts.values.count, operation["value"] as? Int)
                default: XCTFail("Unhandled fixture operation")
                }
            }
            await fulfillment(of: [allCompleted], timeout: 2)
            try equalJSON(posts.values, expect["post_data_identifiers"]!, "CHOOSE-\(id)")
            if let successes = expect["successful_requests"] as? [String] {
                XCTAssertEqual(outcomes.values.filter { $0.1 }.map(\.0).sorted(), successes.sorted())
            }
            if let failures = expect["failure_requests"] as? [String] {
                XCTAssertEqual(outcomes.values.filter { !$0.1 }.map(\.0).sorted(), failures.sorted())
            }
            XCTAssertFalse(batcher.isActive)
            XCTAssertTrue(clock.deadlines.isEmpty)
        }
    }

    func testSharedExecutorCountMismatch() async throws {
        let value = try input(26)
        let expect = try expected(26)
        let clock = BatchClock()
        let done = expectation(description: "CHOOSE-026")
        let requests = value["executor_request_ids"] as! [String]
        done.expectedFulfillmentCount = requests.count
        let failed = BatchRecord<String>()
        let batcher = PendingChooseBatcher<String, String>(schedule: clock.schedule) { _ in value["executor_results"] as! [String] }
        for name in requests {
            batcher.enqueue(id: UUID(), input: name, key: name, group: "g", presentation: false) { result in
                if case .failure(let error) = result {
                    let mismatch = error as? PendingChooseBatcher<String, String>.CountMismatch
                    XCTAssertEqual(mismatch?.expected, requests.count)
                    XCTAssertEqual(mismatch?.actual, (value["executor_results"] as! [String]).count)
                    failed.append(name)
                } else { XCTFail("Mismatch returned success") }
                done.fulfill()
            }
        }
        clock.advance(10)
        await fulfillment(of: [done], timeout: 2)
        XCTAssertEqual(failed.values.sorted(), (expect["failure_requests"] as! [String]).sorted())
    }

    func testNativeTypedContextRejectsTheUnrepresentableCycleFixture() throws {
        let value = try input(28)
        let requests = value["requests"] as! [Object]
        let validSentinel = requests[0]["context_patch"] as! Object
        let sentinel: JSONValue = try decode(JSONValue.self, validSentinel)
        XCTAssertNoThrow(try ChooseBatchRequest.canonical(sentinel))
        // Native PageContext attributes are string-valued: the literal map and
        // the cycle descriptor cannot enter either the wire encoder or dedup.
        var context = try fixture["defaults"] as! Object
        context = context["context"] as! Object
        context["attributes"] = validSentinel["attributes"]
        XCTAssertThrowsError(try decode(PageContext.self, context))
        XCTAssertNotNil(requests[1]["context_attribute_construction"])
        struct InvalidJSON: Encodable {
            func encode(to encoder: Encoder) throws {
                throw EncodingError.invalidValue("invalid", .init(codingPath: encoder.codingPath, debugDescription: "Not a JSON value"))
            }
        }
        XCTAssertThrowsError(try ChooseBatchRequest.canonical(InvalidJSON()))
    }

    func testSharedIndependentGroupDetailsAndNoShowWireShapes() async throws {
        for id in [18, 36, 41] {
            let value = try input(id)
            let expect = try expected(id)
            let fixture = TemporarySDKFixture()
            let sdk = fixture.initialize()
            let server = try RecordingServer()
            try await server.start()
            defer { server.stop() }
            sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
            let page = PageContext(type: .other, data: [], location: "/independent")
            let requests = value["requests"] as! [Object]
            let response = value["response"] as? Object ?? ["user": ["uid": "u", "ses": "s"], "data": []]
            let responses = value["responses_by_request"] as? [String: Object]
            let completeResponses = responses?.mapValues(completeFixtureResponse)
            server.setResponseHandler { request in
                let item = (request.body["data"] as? [Object])?.first
                let selected = item?["campaignId"] != nil ? "a" : "b"
                return .init(json: completeResponses?[selected] ?? response)
            }
            let repo = GravityRepository.instance
            let expectedRaw = try decode(JSONValue.self, completeResponses?["a"] ?? response)
            async let independent: GravityDataResponse<ContentResponse>? = {
                let request = requests[0]
                if let group = request["group"] as? String {
                    return await repo.chooseByGroupWithDetails(group: group, options: Options(), contentSettings: ContentSettings(), pageContext: page)
                }
                if let campaign = request["campaignId"] as? String {
                    // The same isolated repository API used by NoShow; full
                    // tracking/root/presentation lifecycle is tested separately.
                    return await repo.chooseByCampaignIdWithDetails(campaignId: campaign, options: Options(), contentSettings: ContentSettings(), pageContext: page)
                }
                return await repo.chooseBySelectorWithDetails(selector: request["selector"] as! String, options: Options(), contentSettings: ContentSettings(), pageContext: page)
            }()
            async let ordinary = sdk.getContentBySelector(selector: requests[1]["selector"] as! String, pageContext: page)
            let (raw, content) = await (independent, ordinary)
            if let campaigns = expect["presentation_result_campaigns"] {
                try equalJSON(content?.data.flatMap { $0.payload.map(\.campaignId) } ?? [], campaigns, "CHOOSE-\(id)")
            }
            XCTAssertEqual(raw?.json, expectedRaw, "CHOOSE-\(id)")
            XCTAssertEqual(server.recorded.count, expect["post_count"] as? Int, "CHOOSE-\(id)")
            XCTAssertTrue(server.recorded.allSatisfy { ($0.body["data"] as? [Object])?.count == 1 })
            let actualIdentifiers = server.recorded.map { post in
                (post.body["data"] as! [Object]).map { item in
                    (item["selector"] as? String).map { "sel:" + $0 }
                        ?? (item["campaignId"] as? String).map { "cid:" + $0 }
                        ?? "group:" + (item["group"] as! String)
                }
            }
            XCTAssertEqual(actualIdentifiers.sorted { $0.joined() < $1.joined() },
                (expect["post_data_identifiers"] as! [[String]]).sorted { $0.joined() < $1.joined() })
        }
    }

    func testSharedAnchorIdentityRefetchPrimitive() async throws {
        // C-005's mounted-host integration arrives on feature/tooltip-anchors;
        // this executes A-023's old-waiter removal/new-identity schedule primitive.
        let value = try input(47)
        let expect = try expected(47)
        let clock = BatchClock()
        let done = expectation(description: "CHOOSE-047 fresh identity")
        let sent = BatchRecord<String>()
        let batcher = PendingChooseBatcher<String, String>(schedule: clock.schedule) { work in
            work.forEach { sent.append($0.input) }; return work.map(\.input)
        }
        var oldInvalidated = 0
        let old = (value["requests"] as! [Object])[0]
        batcher.enqueue(id: UUID(), input: old["request_id"] as! String, key: "old", group: "old", presentation: true) { result in
            if case .failure = result { oldInvalidated += 1 }
        }
        batcher.invalidatePresentations()
        batcher.enqueue(id: UUID(), input: "new", key: "new", group: "new", presentation: true) { _ in done.fulfill() }
        clock.advance(10)
        await fulfillment(of: [done], timeout: 2)
        XCTAssertEqual(oldInvalidated, 1)
        XCTAssertEqual(sent.values.filter { $0 == "anchor-old" }.count, expect["posts_under_old_identity"] as? Int)
        XCTAssertEqual(sent.values.filter { $0 == "new" }.count, expect["posts_under_new_identity"] as? Int)
    }
    private func completeFixtureResponse(_ response: Object) -> Object {
        var response = response
        response["data"] = (response["data"] as? [Object] ?? []).map { campaign -> Object in
            var campaign = campaign
            campaign["payload"] = (campaign["payload"] as? [Object] ?? []).map { payload -> Object in
                var payload = payload
                for key in ["experienceId", "variationId", "decisionId"] where payload[key] == nil { payload[key] = "fixture" }
                return payload
            }
            return campaign
        }
        return response
    }

    // Some demux-only vectors abbreviate required native variation metadata.
    // Construct their models explicitly; never change the frozen wire artifact.
    private func fixtureResponse(_ raw: Object) throws -> ContentResponse {
        ContentResponse(user: try raw["user"].map { try decode(User.self, $0) },
            data: (raw["data"] as? [Object] ?? []).map { campaign in
                Campaign(selector: campaign["selector"] as? String,
                    payload: (campaign["payload"] as? [Object] ?? []).map { payload in
                        CampaignVariation(campaignId: payload["campaignId"] as! String,
                            experienceId: payload["experienceId"] as? String ?? "",
                            variationId: payload["variationId"] as? String ?? "",
                            decisionId: payload["decisionId"] as? String ?? "")
                    })
            })
    }

    private func makeItem(_ request: Object) throws -> ChooseBatchRequest.Item {
        let defaults = try fixture["defaults"] as! Object
        return .init(selector: request["selector"] as? String, campaignId: request["campaignId"] as? String,
                     option: try decode(ContentSettings.self, request["item_option"] ?? defaults["item_option"]!),
                     rules: try request["rules"].map { try decode([RtRule].self, $0) })
    }
}

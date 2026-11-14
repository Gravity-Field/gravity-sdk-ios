import XCTest
@testable import GravitySDK

final class ChooseBatchKeyTests: XCTestCase {
    private final class Storage: UserIdStorage {
        func getUserId() -> String? { nil }
        func setUserId(_ uid: String) throws {}
        func removeUserId() throws {}
    }
    func testEveryDedupAndEnvelopeDiscriminatorAndCanonicalOrder() throws {
        let manager = SessionManager(storage: Storage())
        let initial = manager.snapshot(customUser: nil)
        let config = ChooseBatchRequest.Configuration(section: "sec", apiKey: "key")
        let user = User(uid: "u", ses: "s", attributes: ["a": "1", "b": "2"])
        func request(selector: String? = "101", campaign: String? = nil, context: PageContext? = nil,
                     options: Options = Options(), settings: ContentSettings = ContentSettings(),
                     userOverride: User? = nil, custom: Bool = false, rules: [RtRule]? = nil,
                     snapshot: SessionManager.Snapshot? = nil) -> ChooseBatchRequest {
            .init(item: .init(selector: selector, campaignId: campaign, option: settings, rules: rules),
                envelope: .init(configuration: config, ctx: context ?? PageContext(type: .other, data: ["a", "b"], location: "/wire", attributes: ["a": "1", "b": "2"]),
                    options: options, user: userOverride ?? user, isSessionUser: !custom),
                snapshot: snapshot ?? initial, customUser: custom ? (userOverride ?? user) : nil,
                device: Device(userAgent: "fixture", id: nil, permission: nil, tracking: nil))
        }
        let base = request()
        let reordered = request(context: PageContext(type: .other, data: ["a", "b"], location: "/wire", attributes: ["b": "2", "a": "1"]),
                                userOverride: User(uid: "u", ses: "s", attributes: ["b": "2", "a": "1"]))
        XCTAssertEqual(try base.dedupKey, try reordered.dedupKey)
        XCTAssertEqual(try base.groupKey, try reordered.groupKey)
        let rule = RtRule(type: "include", conditions: [RtRuleCondition(field: "sku", arguments: [RtRuleArgument(action: "in", value: ["a", "b"])])])
        let itemChanges = [request(selector: "other"), request(selector: nil, campaign: "101"),
                           request(settings: ContentSettings(skusOnly: true)), request(settings: ContentSettings(fields: ["sku"])),
                           request(rules: []), request(rules: [rule])]
        for changed in itemChanges {
            XCTAssertNotEqual(try base.dedupKey, try changed.dedupKey)
            XCTAssertEqual(try base.groupKey, try changed.groupKey)
        }
        let groupChanges = [request(context: PageContext(type: .other, data: ["b", "a"], location: "/wire", attributes: ["a": "1", "b": "2"])),
                            request(options: Options(isReturnCounter: true)), request(userOverride: User(uid: "different", ses: "s")),
                            request(userOverride: User(uid: "u", ses: "other")), request(userOverride: User(uid: "u", ses: "s", attributes: ["a": "other"])),
                            request(custom: true)]
        for changed in groupChanges {
            XCTAssertNotEqual(try base.dedupKey, try changed.dedupKey)
            XCTAssertNotEqual(try base.groupKey, try changed.groupKey)
        }
        manager.invalidate()
        let newEpoch = request(snapshot: manager.snapshot(customUser: nil))
        XCTAssertNotEqual(try base.dedupKey, try newEpoch.dedupKey)
        XCTAssertEqual(try base.groupKey, try newEpoch.groupKey)
        let reversedRule = RtRule(type: "include", conditions: [RtRuleCondition(field: "sku", arguments: [RtRuleArgument(action: "in", value: ["b", "a"])])])
        XCTAssertNotEqual(try request(rules: [rule]).dedupKey, try request(rules: [reversedRule]).dedupKey)
        XCTAssertNotEqual(try request(rules: [rule, reversedRule]).dedupKey, try request(rules: [reversedRule, rule]).dedupKey)
    }
}

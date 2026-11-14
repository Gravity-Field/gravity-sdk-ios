import Foundation
import Testing
@testable import GravitySDK

private final class ControlledUserDefaults: UserDefaults {
    var refusesWrite = false
    var refusesRemoval = false
    var refusesSync = false
    var synchronizationCount = 0
    var identityCommits: [(String?, String?)] = []

    override func set(_ value: Any?, forKey defaultName: String) {
        if !refusesWrite { super.set(value, forKey: defaultName) }
    }
    override func removeObject(forKey defaultName: String) {
        if !refusesRemoval { super.removeObject(forKey: defaultName) }
    }
    override func synchronize() -> Bool {
        synchronizationCount += 1
        identityCommits.append((object(forKey: "gravity_user_id") as? String,
            object(forKey: "gravity_event_identity_lifetime") as? String))
        return !refusesSync && super.synchronize()
    }
}

struct PrefsUserIdStorageTests {
    @Test(arguments: [false, true])
    func nonStringUidStartsAnonymousAndServerResponseRepairsStorage(boolean: Bool) async throws {
        let name = "GravitySDK.identity-test.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(boolean ? true : 42, forKey: "gravity_user_id")
        let storage = Prefs(userDefaults: defaults)
        #expect(storage.getUserId() == nil)
        let state = SessionManager(storage: storage)
        #expect(await state.getUserId() == nil)
        let request = try await state.beginRequest(customUser: nil, generation: state.generation)
        defer { state.finish(request) }
        #expect(request.user.uid == nil)
        #expect(request.user.ses == nil)
        try state.accept(User(uid: "server-uid", ses: "server-session"), for: request)
        #expect(defaults.object(forKey: "gravity_user_id") as? String == "server-uid")
        #expect(state.cachedUser(customUser: nil).uid == "server-uid")
        #expect(state.cachedUser(customUser: nil).ses == "server-session")
    }

    @Test(arguments: [false, true])
    func resetRemovesNonStringUidAndRestoreWritesString(boolean: Bool) async throws {
        let name = "GravitySDK.identity-test.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(boolean ? true : 42, forKey: "gravity_user_id")
        let state = SessionManager(storage: Prefs(userDefaults: defaults))
        try state.resetUser()
        #expect(defaults.object(forKey: "gravity_user_id") == nil)
        #expect(await state.getUserId() == nil)
        defaults.set(boolean ? true : 42, forKey: "gravity_user_id")
        try state.restoreUserId("restored-uid")
        #expect(defaults.object(forKey: "gravity_user_id") as? String == "restored-uid")
        #expect(await state.getUserId() == "restored-uid")
    }

    @Test(arguments: [false, true])
    func refusedWriteCannotMatchCoercedNumericUid(boolean: Bool) throws {
        let name = "GravitySDK.identity-test.\(UUID())"
        let defaults = try #require(ControlledUserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(boolean ? true : 42, forKey: "gravity_user_id")
        defaults.refusesWrite = true
        let storage = Prefs(userDefaults: defaults)
        #expect(throws: GravityUserIdError.storageWriteFailed) {
            try storage.setUserId(boolean ? "1" : "42")
        }
        #expect(storage.getUserId() == nil)
    }

    @Test func refusedRemovalOfNonStringUidIsReported() throws {
        let name = "GravitySDK.identity-test.\(UUID())"
        let defaults = try #require(ControlledUserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(42, forKey: "gravity_user_id")
        defaults.refusesRemoval = true
        let state = SessionManager(storage: Prefs(userDefaults: defaults))
        #expect(throws: GravityUserIdError.storageRemovalFailed) { try state.resetUser() }
        #expect(defaults.object(forKey: "gravity_user_id") as? Int == 42)
    }

    @Test func refusedWriteOrRemovalIsReportedByReadback() throws {
        let name = "GravitySDK.identity-test.\(UUID())"
        let defaults = try #require(ControlledUserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let storage = Prefs(userDefaults: defaults)
        defaults.refusesWrite = true
        #expect(throws: GravityUserIdError.storageWriteFailed) { try storage.setUserId("new") }
        defaults.refusesWrite = false
        try storage.setUserId("old")
        defaults.refusesRemoval = true
        #expect(throws: GravityUserIdError.storageRemovalFailed) { try storage.removeUserId() }
        #expect(storage.getUserId() == "old")
    }

    @Test func failedSynchronizationIsReportedEvenWhenReadbackMatches() throws {
        let name = "GravitySDK.identity-test.\(UUID())"
        let defaults = try #require(ControlledUserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let storage = Prefs(userDefaults: defaults)
        defaults.refusesSync = true
        #expect(throws: GravityUserIdError.storageWriteFailed) { try storage.setUserId("new") }
        #expect(storage.getUserId() == nil)
        defaults.set("old", forKey: "gravity_user_id")
        #expect(throws: GravityUserIdError.storageRemovalFailed) { try storage.removeUserId() }
        #expect(defaults.synchronizationCount == 3)
    }

    @Test @MainActor func failedRestoreRollsBackVolatileDefaultsAndDoesNotNotify() async throws {
        for original: String? in [nil, "old"] {
            let name = "GravitySDK.identity-test.\(UUID())"
            let defaults = try #require(ControlledUserDefaults(suiteName: name))
            defer { defaults.removePersistentDomain(forName: name) }
            let storage = Prefs(userDefaults: defaults)
            let state = SessionManager(storage: storage)
            if let original { try state.restoreUserId(original) }
            var changes: [String?] = []
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            state.setListener { changes.append($0) }
            defaults.refusesSync = true
            #expect(throws: GravityUserIdError.storageWriteFailed) { try state.restoreUserId("new") }
            #expect(await state.getUserId() == original)
            #expect(storage.getUserId() == original)
            let request = try await state.beginRequest(customUser: nil, generation: state.generation)
            #expect(request.user.uid == original)
            #expect(request.user.ses == nil)
            state.finish(request)
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            #expect(changes.isEmpty)
        }
    }

    @Test func unchangedUidAndAbsentRemovalDoNotSynchronize() throws {
        let name = "GravitySDK.identity-test.\(UUID())"
        let defaults = try #require(ControlledUserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let storage = Prefs(userDefaults: defaults)
        try storage.setUserId("same")
        try storage.setUserId("same")
        #expect(defaults.synchronizationCount == 1)
        try storage.removeUserId()
        try storage.removeUserId()
        #expect(defaults.synchronizationCount == 2)
    }

    @Test func deviceIdDoesNotForceSynchronization() throws {
        let name = "GravitySDK.identity-test.\(UUID())"
        let defaults = try #require(ControlledUserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let storage = Prefs(userDefaults: defaults)
        storage.setDeviceId("device")
        #expect(defaults.synchronizationCount == 0)
    }
}


extension PrefsUserIdStorageTests {
    @Test func explicitIdentityAndTokenShareTheSamePreferencesCommit() throws {
        let name = "GravitySDK.identity-test.\(UUID())"
        let defaults = try #require(ControlledUserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let storage = Prefs(userDefaults: defaults)
        let state = SessionManager(storage: storage)
        try state.restoreUserId("original")
        let first = try #require(defaults.object(forKey: "gravity_event_identity_lifetime") as? String)
        #expect(defaults.identityCommits.count == 1)
        #expect(defaults.identityCommits[0].0 == "original")
        #expect(defaults.identityCommits[0].1 == first)
        try state.restoreUserId("original")
        let second = try #require(defaults.object(forKey: "gravity_event_identity_lifetime") as? String)
        #expect(second != first)
        #expect(defaults.identityCommits.count == 2)
        try state.resetUser()
        let third = try #require(defaults.object(forKey: "gravity_event_identity_lifetime") as? String)
        #expect(third != second)
        #expect(defaults.identityCommits.count == 3)
        #expect(defaults.identityCommits[2].0 == nil)
        #expect(defaults.identityCommits[2].1 == third)
        // A server-assigned UID belongs to the existing lifetime.
        try storage.setUserId("server-uid")
        #expect(defaults.object(forKey: "gravity_event_identity_lifetime") as? String == third)
    }
}

extension PrefsUserIdStorageTests {
    @Test(arguments: [false, true])
    func failedIdentityPersistenceKeepsApiSemanticsAndRepairsWithServerUid(reset: Bool) async throws {
        let name = "GravitySDK.identity-test.\(UUID())"
        let defaults = try #require(ControlledUserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let storage = Prefs(userDefaults: defaults)
        let state = SessionManager(storage: storage)
        try state.restoreUserId("old")
        let lifetime = EventIdentityLifetime(storage: storage)
        let original = lifetime.snapshot()
        defaults.refusesSync = true
        if reset {
            #expect(throws: GravityUserIdError.storageRemovalFailed) {
                try lifetime.end { try state.resetUser() }
            }
            #expect(state.cachedUser(customUser: nil).uid == nil)
        } else {
            #expect(throws: GravityUserIdError.storageWriteFailed) {
                try lifetime.end { try state.restoreUserId("new") }
            }
            #expect(state.cachedUser(customUser: nil).uid == "old")
            // A queue-only repair refusal must not add an error to a normal
            // successful echo of an already stored UID.
            let echo = try await state.beginRequest(customUser: nil, generation: state.generation)
            try state.accept(User(uid: "old"), for: echo)
            state.finish(echo)
        }
        #expect(lifetime.snapshot().token == nil)
        #expect(!lifetime.matches(original.token, process: original.processToken))
        defaults.refusesSync = false
        let request = try await state.beginRequest(customUser: nil, generation: state.generation)
        let uid = reset ? "server-after-reset" : "old"
        try state.accept(User(uid: uid), for: request)
        state.finish(request)
        #expect(state.cachedUser(customUser: nil).uid == uid)
        #expect(storage.getUserId() == uid)
        let repaired = lifetime.snapshot()
        #expect(repaired.token != nil)
        #expect(repaired.token != original.token)
        let restarted = EventIdentityLifetime(storage: Prefs(userDefaults: defaults))
        #expect(!restarted.matches(original.token))
        #expect(restarted.matches(repaired.token))
    }
}

extension PrefsUserIdStorageTests {
    @Test func failedTokenWriteDoesNotPersistProcessOnlyFinalization() async throws {
        let name = "GravitySDK.identity-test.\(UUID())"
        let defaults = try #require(ControlledUserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let storage = Prefs(userDefaults: defaults)
        let state = SessionManager(storage: storage)
        try state.restoreUserId("old")
        let lifetime = EventIdentityLifetime(storage: storage)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("events.json")
        let queue = OfflineEventQueue(fileURL: file, identityLifetime: lifetime, send: { _ in throw URLError(.notConnectedToInternet) })
        let anonymous = Data(#"{"user":{},"data":[]}"#.utf8)
        let held = await queue.reserve(body: anonymous, endpoint: "http://localhost/event", generation: queue.generationToken())
        let entry = try #require(held?.entry)
        defaults.refusesSync = true
        #expect(throws: GravityUserIdError.storageWriteFailed) {
            try lifetime.end { try state.restoreUserId("new") }
        }
        let proposed = Data(#"{"user":{"uid":"old"},"data":[]}"#.utf8)
        let current = try await queue.resolveBody(id: entry.id, body: proposed, generation: queue.generationToken())
        #expect(current?.body == anonymous)
        #expect(current?.finalAnonymous != true)
        await queue.stop()
        // Fresh process: the failed write left the old durable token intact.
        let fresh = EventIdentityLifetime(storage: Prefs(userDefaults: defaults))
        let replay = OfflineEventQueue(fileURL: file, identityLifetime: fresh, send: { _ in throw URLError(.notConnectedToInternet) })
        let resolved = try await replay.resolveBody(id: entry.id, body: proposed, generation: replay.generationToken())
        #expect(resolved?.body == proposed)
        await replay.stop()
    }
}

extension PrefsUserIdStorageTests {
    @Test func queueTokenPreservesPlainUidKeyForRollback() throws {
        let name = "GravitySDK.identity-test.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let storage = Prefs(userDefaults: defaults)
        try storage.restoreUserId("plain-uid")
        #expect(defaults.object(forKey: "gravity_user_id") as? String == "plain-uid")
        #expect(defaults.object(forKey: "gravity_event_identity_lifetime") as? String != nil)
        #expect(defaults.object(forKey: "gravity_event_identity_lifetime") as? String != "plain-uid")
        // The previous SDK reads exactly this existing key as a plain String.
        #expect(defaults.string(forKey: "gravity_user_id") == "plain-uid")
    }
}

import Foundation
import Testing
@testable import GravitySDK

private final class InlineMemoryStorage: UserIdStorage {
    private var uid: String?
    func getUserId() -> String? { uid }
    func setUserId(_ uid: String) throws { self.uid = uid }
    func removeUserId() throws { uid = nil }
}

@MainActor struct InlineContentStateTests {
    @Test func nilResponseIsCachedOnlyForCurrentIdentity() throws {
        let sessions = SessionManager(storage: InlineMemoryStorage())
        let state = InlineContentState<String>(sessions: sessions)
        state.appear()
        let load = try #require(state.begin())
        #expect(!state.complete(load, value: nil, height: 0))
        #expect(!state.isLoading)
        state.disappear()
        state.appear()
        #expect(state.begin() == nil)
        sessions.invalidate()
        #expect(state.begin() != nil)
        state.clear()
        #expect(state.begin() != nil)
    }

    @Test func visibilityBelongsToAcceptedLoadAcrossTrackerRecreation() throws {
        let state = InlineContentState<String>(sessions: SessionManager(storage: InlineMemoryStorage()))
        state.appear()
        let first = try #require(state.begin())
        state.complete(first, value: "same", height: 100)
        let firstID = try #require(state.openingID)
        #expect(state.markVisible(openingID: firstID))
        state.disappear(); state.appear()
        #expect(!state.markVisible(openingID: firstID))
        state.clear()
        #expect(!state.markVisible(openingID: firstID))
        let second = try #require(state.begin())
        state.complete(second, value: "same", height: 100)
        let secondID = try #require(state.openingID)
        #expect(firstID != secondID)
        #expect(!state.markVisible(openingID: firstID))
        #expect(state.markVisible(openingID: secondID))
        #expect(!state.markVisible(openingID: secondID))
    }

    @Test func newPageContextClearsRenderedContent() throws {
        let state = InlineContentState<String>(sessions: SessionManager(storage: InlineMemoryStorage()))
        state.appear()
        let empty = try #require(state.begin())
        state.complete(empty, value: nil, height: 0)
        state.pageContextChanged()
        let retry = try #require(state.begin())
        state.complete(retry, value: "rendered", height: 80)
        state.pageContextChanged()
        #expect(state.value == nil)
        #expect(state.height == 0)
        #expect(state.begin() != nil)
    }

    @Test(arguments: [true, false], [true, false])
    func changedContextImmediatelyInvalidatesOldLoad(succeeded: Bool, mounted: Bool) throws {
        let state = InlineContentState<String>(sessions: SessionManager(storage: InlineMemoryStorage()))
        state.appear()
        let old = try #require(state.begin())
        state.pageContextChanged()
        if !mounted { state.disappear() }
        #expect(!state.complete(old, value: succeeded ? "old-context" : nil, height: 80))
        #expect(state.value == nil)
        if !mounted { #expect(state.begin() == nil); state.appear() }
        let current = try #require(state.begin())
        #expect(!state.complete(current, value: "new-context", height: 100))
        #expect(state.value == "new-context")
        #expect(state.begin() == nil)
    }

    @Test func currentResponseIsRetainedWhileOffscreen() throws {
        let sessions = SessionManager(storage: InlineMemoryStorage())
        let state = InlineContentState<String>(sessions: sessions)
        state.appear()
        let load = try #require(state.begin())
        state.disappear()
        #expect(!state.complete(load, value: "current-user", height: 120))
        #expect(state.value == "current-user")
        #expect(state.height == 120)
        #expect(!state.isLoading)
        state.appear()
        #expect(state.begin() == nil)
    }

    @Test func remountKeepsTheInFlightCurrentRequest() throws {
        let sessions = SessionManager(storage: InlineMemoryStorage())
        let state = InlineContentState<String>(sessions: sessions)
        state.appear()
        let load = try #require(state.begin())
        state.disappear()
        state.appear()
        #expect(state.begin() == nil)
        #expect(!state.complete(load, value: "current-user", height: 120))
        #expect(state.value == "current-user")
    }

    @Test(arguments: [true, false])
    func staleOffscreenResponseWaitsForMountBeforeRetry(succeeded: Bool) throws {
        let sessions = SessionManager(storage: InlineMemoryStorage())
        let state = InlineContentState<String>(sessions: sessions)
        state.appear()
        let load = try #require(state.begin())
        state.disappear()
        sessions.invalidate()
        #expect(!state.complete(load, value: succeeded ? "previous-user" : nil, height: 120))
        #expect(state.value == nil)
        #expect(state.height == nil)
        #expect(state.begin() == nil)
        state.appear()
        let current = try #require(state.begin())
        #expect(!state.complete(current, value: "current-user", height: 80))
        #expect(state.value == "current-user")
    }

    @Test func unmountedLoadCannotRetryOrReplaceARemountedLoad() throws {
        let sessions = SessionManager(storage: InlineMemoryStorage())
        let state = InlineContentState<String>(sessions: sessions)
        #expect(state.begin() == nil)
        state.appear()
        let old = try #require(state.begin())
        state.disappear()
        sessions.invalidate()
        #expect(state.begin() == nil)
        state.appear()
        let current = try #require(state.begin())
        #expect(!state.complete(old, value: "previous-user", height: 120))
        #expect(state.value == nil)
        #expect(state.isLoading)
        #expect(!state.complete(current, value: "current-user", height: 80))
        #expect(state.value == "current-user")
    }

    @Test(arguments: [true, false])
    func identityChangeBeforeUiCommitKeepsLoadingForCurrentUser(succeeded: Bool) throws {
        let sessions = SessionManager(storage: InlineMemoryStorage())
        let state = InlineContentState<String>(sessions: sessions)
        state.appear()
        let load = try #require(state.begin())
        sessions.invalidate()
        #expect(state.complete(load, value: succeeded ? "previous-user" : nil, height: succeeded ? 120 : 0))
        #expect(state.value == nil)
        #expect(state.isLoading)
        #expect(state.height == nil)
        // A repeated completion must not launch a second replacement request.
        #expect(!state.complete(load, value: "previous-user", height: 120))
        let current = try #require(state.begin())
        #expect(!state.complete(current, value: "current-user", height: 80))
        #expect(state.value == "current-user")
        #expect(state.height == 80)
        #expect(!state.isLoading)
    }

    @Test func identityChangeInvalidatesAlreadyRenderedContent() async throws {
        let sessions = SessionManager(storage: InlineMemoryStorage())
        let state = InlineContentState<String>(sessions: sessions)
        state.appear()
        let load = try #require(state.begin())
        state.complete(load, value: "previous-user", height: 120)
        #expect(state.value == "previous-user")
        try sessions.restoreUserId("new")
        await drainMainQueue()
        #expect(state.value == nil)
        #expect(state.isLoading)
        #expect(state.height == 0)
        let current = try #require(state.begin())
        state.complete(current, value: "current-user", height: 80)
        #expect(state.value == "current-user")
    }

    @Test func staleIdentityCannotConsumeImpressionsBeforeUiInvalidation() throws {
        let sessions = SessionManager(storage: InlineMemoryStorage())
        let state = InlineContentState<String>(sessions: sessions)
        state.appear()
        let load = try #require(state.begin())
        state.complete(load, value: "previous-user", height: 120)
        let opening = try #require(state.openingID)
        sessions.invalidate()
        #expect(!state.markImpressed(openingID: opening))
        #expect(!state.markVisible(openingID: opening))
    }

    @Test func delayedInvalidationCannotEraseARequestStartedForTheNewIdentity() async throws {
        let sessions = SessionManager(storage: InlineMemoryStorage())
        let state = InlineContentState<String>(sessions: sessions)
        state.appear()
        sessions.invalidate()
        let current = try #require(state.begin())
        state.complete(current, value: "current-user", height: 80)
        await drainMainQueue()
        #expect(state.value == "current-user")
        #expect(state.height == 80)
        #expect(!state.isLoading)
    }

    @Test func supersededLoadCannotRepopulateAnEmptyPlacement() throws {
        let sessions = SessionManager(storage: InlineMemoryStorage())
        let state = InlineContentState<String>(sessions: sessions)
        state.appear()
        let old = try #require(state.begin())
        state.clear()
        state.complete(old, value: "previous-user", height: 120)
        #expect(state.value == nil)
        #expect(!state.isLoading)
    }

    @Test func impressionBelongsToCompletedLoadAndDoesNotConsumeVisibility() throws {
        let state = InlineContentState<String>(sessions: SessionManager(storage: InlineMemoryStorage()))
        #expect(!state.markImpressed(openingID: nil))
        state.appear()
        let load = try #require(state.begin())
        #expect(!state.markImpressed(openingID: UUID()))
        state.complete(load, value: "same", height: 100)
        let id = try #require(state.openingID)
        #expect(state.markImpressed(openingID: id))
        #expect(state.markVisible(openingID: id))
        state.disappear(); state.appear()
        #expect(state.begin() == nil)
        #expect(!state.markImpressed(openingID: id))
        #expect(!state.markVisible(openingID: id))
    }

    @Test(arguments: ["selector", "context", "rules", "identity", "reload"])
    func newLoadHasNewImpressionEvenWithSameValue(reason: String) throws {
        let sessions = SessionManager(storage: InlineMemoryStorage())
        let state = InlineContentState<String>(sessions: sessions)
        state.appear()
        let first = try #require(state.begin())
        state.complete(first, value: "same", height: 100)
        let oldID = try #require(state.openingID)
        #expect(state.markImpressed(openingID: oldID))
        if reason == "identity" { sessions.invalidate() }
        if reason == "context" { state.pageContextChanged() } else { state.clear() }
        #expect(!state.markImpressed(openingID: oldID))
        let second = try #require(state.begin())
        state.disappear()
        state.complete(second, value: "same", height: 100)
        let currentID = try #require(state.openingID)
        state.appear()
        #expect(state.begin() == nil)
        #expect(!state.markImpressed(openingID: oldID))
        #expect(state.markImpressed(openingID: currentID))
        #expect(!state.markImpressed(openingID: currentID))
    }

    @Test func twoPlacementsOwnIndependentImpressionsAndEmptyLoadsDoNotCount() throws {
        let sessions = SessionManager(storage: InlineMemoryStorage())
        for value: String? in ["same", "same", nil] {
            let state = InlineContentState<String>(sessions: sessions)
            state.appear()
            let load = try #require(state.begin())
            state.complete(load, value: value, height: 100)
            #expect(state.markImpressed(openingID: state.openingID) == (value != nil))
            #expect(!state.markImpressed(openingID: state.openingID))
        }
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}

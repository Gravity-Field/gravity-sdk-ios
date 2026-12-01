import Foundation
import XCTest
@testable import GravitySDK

@MainActor
final class CursorPaginatorTests: XCTestCase {

    private struct Row: Equatable {
        let id: String
        var version = 1
    }

    /// Returns queued results and records requested cursors; `gate` holds a load before it returns.
    private final class Source: @unchecked Sendable {
        private let lock = NSLock()
        private var queued: [PageResult<Row>] = []
        private var requested: [String?] = []
        private var nextGate: AsyncGate?

        var cursors: [String?] { locked { requested } }

        var gate: AsyncGate? {
            get { locked { nextGate } }
            set { locked { nextGate = newValue } }
        }

        func enqueue(_ result: PageResult<Row>) {
            locked { queued.append(result) }
        }

        func load(_ cursor: String?) async -> PageResult<Row> {
            let (result, gate) = take(cursor)
            await gate?.wait()
            return result
        }

        private func take(_ cursor: String?) -> (PageResult<Row>, AsyncGate?) {
            locked {
                requested.append(cursor)
                return (queued.removeFirst(), nextGate)
            }
        }

        private func locked<T>(_ body: () -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body()
        }
    }

    private let failure = AssistantApiFailure(.server, status: 503)
    private let source = Source()
    private lazy var paginator = CursorPaginator<Row>(key: { $0.id }) { [source] in await source.load($0) }

    private func settle() async {
        let deadline = Date().addingTimeInterval(2)
        while (paginator.state.refresh == .loading || paginator.state.append == .loading) && Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    func testNextPageIsMergedByKey() async {
        source.enqueue(.page([Row(id: "a"), Row(id: "b")], nextCursor: "c1"))
        source.enqueue(.page([Row(id: "b", version: 2), Row(id: "c")], nextCursor: nil))

        paginator.refresh()
        await settle()
        XCTAssertTrue(paginator.state.canLoadMore)
        paginator.loadMore()
        await settle()

        XCTAssertEqual(paginator.state.items, [Row(id: "a"), Row(id: "b", version: 2), Row(id: "c")])
        XCTAssertEqual(source.cursors, [nil, "c1"])
        XCTAssertFalse(paginator.state.canLoadMore)
    }

    func testRefreshReplacesRows() async {
        source.enqueue(.page([Row(id: "a")], nextCursor: nil))
        source.enqueue(.page([Row(id: "b")], nextCursor: nil))

        paginator.refresh()
        await settle()
        paginator.refresh()
        await settle()

        XCTAssertEqual(paginator.state.items, [Row(id: "b")])
    }

    func testNextPageFailureKeepsRowsAndIsRetried() async {
        source.enqueue(.page([Row(id: "a")], nextCursor: "c1"))
        source.enqueue(.error(failure))
        source.enqueue(.page([Row(id: "b")], nextCursor: nil))

        paginator.refresh()
        await settle()
        paginator.loadMore()
        await settle()

        XCTAssertEqual(paginator.state.items, [Row(id: "a")])
        XCTAssertEqual(paginator.state.append, .failed(failure))

        paginator.retry()
        await settle()

        XCTAssertEqual(paginator.state.items, [Row(id: "a"), Row(id: "b")])
        XCTAssertEqual(paginator.state.append, .idle)
        XCTAssertEqual(source.cursors, [nil, "c1", "c1"])
    }

    func testRefreshStartsFromEmptyList() async {
        source.enqueue(.page([Row(id: "a")], nextCursor: "c1"))
        source.enqueue(.error(failure))

        paginator.refresh()
        await settle()
        let gate = AsyncGate()
        source.gate = gate
        paginator.refresh()

        XCTAssertEqual(paginator.state.items, [])
        XCTAssertEqual(paginator.state.refresh, .loading)
        XCTAssertFalse(paginator.state.isLoaded)
        XCTAssertFalse(paginator.state.canLoadMore)

        gate.open()
        await settle()

        XCTAssertEqual(paginator.state.items, [])
        XCTAssertEqual(paginator.state.refresh, .failed(failure))
    }

    func testInvalidCursorReloadsFirstPage() async {
        source.enqueue(.page([Row(id: "a")], nextCursor: "c1"))
        source.enqueue(.invalid(failure))
        source.enqueue(.page([Row(id: "b")], nextCursor: nil))

        paginator.refresh()
        await settle()
        paginator.loadMore()
        await settle()

        XCTAssertEqual(paginator.state.items, [Row(id: "b")])
        XCTAssertEqual(source.cursors, [nil, "c1", nil])
    }

    func testInvalidResultRestartsOnlyOnceInARow() async {
        source.enqueue(.invalid(failure))
        source.enqueue(.invalid(failure))

        paginator.refresh()
        await settle()

        XCTAssertEqual(paginator.state.refresh, .failed(failure))
        XCTAssertEqual(source.cursors, [nil, nil])
    }

    func testSupersededLoadIsDropped() async {
        let source = self.source
        let first = AsyncGate()
        source.gate = first
        source.enqueue(.page([Row(id: "old")], nextCursor: nil))
        paginator.refresh()
        await waitUntil { source.cursors.count == 1 }

        source.gate = nil
        source.enqueue(.page([Row(id: "new")], nextCursor: nil))
        paginator.refresh()
        await settle()
        first.open()
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(paginator.state.items, [Row(id: "new")])
    }

    func testCancelledLoadDoesNotBlockNextOpening() async {
        let source = self.source
        let stalled = AsyncGate()
        source.gate = stalled
        source.enqueue(.page([Row(id: "a")], nextCursor: nil))
        paginator.refresh()
        await waitUntil { source.cursors.count == 1 }
        paginator.cancel()

        XCTAssertEqual(paginator.state.refresh, .idle)

        source.gate = nil
        source.enqueue(.page([Row(id: "b")], nextCursor: nil))
        paginator.refresh()
        await settle()
        stalled.open()
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(paginator.state.items, [Row(id: "b")])
    }
}

@MainActor
final class AssistantDialogsListTests: XCTestCase {

    private let api = FakeShoppingApi()
    private lazy var access = AssistantAccessManager(guests: GuestSessions(api: api, storage: MemorySessionStorage()))
    private let guest = AssistantAccessOwner(section: "demo-section", uid: "uid-123", access: .guest)
    private var expiredSessions = 0

    private let older = ShoppingDialog(threadId: "thread-1", title: "Рюкзак", updatedAt: Date(timeIntervalSince1970: 1))
    private let newer = ShoppingDialog(threadId: "thread-2", title: "Обувь", updatedAt: Date(timeIntervalSince1970: 2))

    private lazy var list = AssistantDialogsList(api: api, access: access) { [weak self] in
        self?.expiredSessions += 1
    }

    private func page(_ items: [ShoppingDialog], nextCursor: String? = nil) -> AssistantApiResult<ShoppingDialogsPage> {
        .success(ShoppingDialogsPage(items: items, nextCursor: nextCursor))
    }

    private func settle() async {
        let deadline = Date().addingTimeInterval(2)
        while (list.state.refresh == .loading || list.state.append == .loading) && Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    private func anotherUser() -> AssistantAccessOwner {
        AssistantAccessOwner(section: guest.section, uid: "uid-456", access: guest.access)
    }

    func testFirstPageIsLoadedWithGuestTokenInServerOrder() async {
        api.dialogsAnswers = [page([older, newer])]

        list.open(guest, activeThreadId: "thread-1")
        await settle()

        XCTAssertEqual(list.dialogs, [older, newer])
        XCTAssertEqual(list.activeThreadId, "thread-1")
        XCTAssertEqual(api.dialogsCalls.map { $0.cursor }, [nil])
        XCTAssertEqual(api.dialogsCalls.map { $0.token }, ["token-1"])
        XCTAssertFalse(list.state.canLoadMore)
    }

    func testInvalidCursorReloadsFirstPage() async {
        api.dialogsAnswers = [
            page([newer], nextCursor: "c1"),
            httpFailure(400, "INVALID_CURSOR"),
            page([newer, older]),
        ]

        list.open(guest, activeThreadId: nil)
        await settle()
        list.loadMore()
        await settle()

        XCTAssertEqual(list.dialogs, [newer, older])
        XCTAssertEqual(api.dialogsCalls.map { $0.cursor }, [nil, "c1", nil])
    }

    func testNextPageIsAppendedToTheEnd() async {
        api.dialogsAnswers = [page([older], nextCursor: "c1"), page([newer])]

        list.open(guest, activeThreadId: nil)
        await settle()
        list.loadMore()
        await settle()

        XCTAssertEqual(list.dialogs, [older, newer])
    }

    func testNextPageFailureKeepsRows() async {
        api.dialogsAnswers = [page([newer], nextCursor: "c1"), httpFailure(503)]

        list.open(guest, activeThreadId: nil)
        await settle()
        list.loadMore()
        await settle()

        XCTAssertEqual(list.dialogs, [newer])
        guard case let .failed(failure) = list.state.append else {
            return XCTFail("Expected a failed page, got \(list.state.append)")
        }
        XCTAssertEqual(failure.status, 503)
    }

    func testExpiredGuestSessionReloadsFirstPageOfNewSessionOnce() async {
        api.dialogsAnswers = [httpFailure(401, "INVALID_GUEST_TOKEN"), page([])]

        list.open(guest, activeThreadId: nil)
        await settle()

        XCTAssertEqual(expiredSessions, 1)
        XCTAssertEqual(api.dialogsCalls.map { $0.cursor }, [nil, nil])
        XCTAssertEqual(api.dialogsCalls.map { $0.token }, ["token-1", "token-2"])
        XCTAssertEqual(list.state.refresh, .idle)
        XCTAssertTrue(list.state.isLoaded)
    }

    func testReopeningStartsFromEmptyList() async {
        api.dialogsAnswers = [page([newer])]
        list.open(guest, activeThreadId: nil)
        await settle()
        list.close()

        XCTAssertEqual(list.dialogs, [])

        api.dialogsAnswers = [page([newer, older])]
        list.open(guest, activeThreadId: nil)

        XCTAssertEqual(list.dialogs, [])
        XCTAssertEqual(list.state.refresh, .loading)
        await settle()
        XCTAssertEqual(list.dialogs, [newer, older])
    }

    func testReopeningHiddenListKeepsPages() async {
        api.dialogsAnswers = [page([newer], nextCursor: "c1"), page([older])]
        list.open(guest, activeThreadId: nil)
        await settle()
        list.loadMore()
        await settle()
        list.hide()

        list.reopen(guest, activeThreadId: "thread-1")
        await settle()

        XCTAssertTrue(list.isOpen)
        XCTAssertEqual(list.dialogs, [newer, older])
        XCTAssertEqual(api.dialogsCalls.count, 2)
        XCTAssertEqual(list.activeThreadId, "thread-1")
    }

    func testOpeningAfterHideStartsAnew() async {
        api.dialogsAnswers = [page([newer]), page([older])]
        list.open(guest, activeThreadId: nil)
        await settle()
        list.hide()

        list.open(guest, activeThreadId: nil)

        XCTAssertEqual(list.dialogs, [])
        await settle()
        XCTAssertEqual(list.dialogs, [older])
    }

    func testReopeningForAnotherUserLoadsAnew() async {
        api.dialogsAnswers = [page([newer]), page([older])]
        list.open(guest, activeThreadId: nil)
        await settle()
        list.hide()

        list.reopen(anotherUser(), activeThreadId: nil)

        XCTAssertEqual(list.dialogs, [])
        await settle()
        XCTAssertEqual(list.dialogs, [older])
    }

    func testAnotherUserStartsFromEmptyList() async {
        api.dialogsAnswers = [page([newer])]
        list.open(guest, activeThreadId: nil)
        await settle()
        list.close()

        api.dialogsAnswers = [page([older])]
        list.open(anotherUser(), activeThreadId: nil)

        XCTAssertEqual(list.dialogs, [])
        await settle()
        XCTAssertEqual(list.dialogs, [older])
    }
}

import Foundation

/// Dialogs of the guest session, shown over the chat. Each opening loads the list from the
/// first page; returning from a dialog selected in it shows the list as it was left.
@MainActor
internal final class AssistantDialogsList: ObservableObject {

    private static let pageSize = 20
    private static let invalidCursor = "INVALID_CURSOR"

    private let api: ShoppingApi
    private let access: AssistantAccessManager

    /// Called when a page fails to load for a reason other than an expired session or cursor.
    private let onLoadFailed: (AssistantApiFailure) -> Void

    /// Called when the guest session behind the list has expired.
    private let onGuestSessionExpired: () -> Void

    private var owner: AssistantAccessOwner?

    @Published private(set) var isOpen = false

    /// Thread of the dialog shown in the chat when the list was opened.
    @Published private(set) var activeThreadId: String?

    private lazy var paginator: CursorPaginator<ShoppingDialog> = {
        let paginator = CursorPaginator<ShoppingDialog>(key: { $0.threadId }) { [weak self] cursor in
            guard let self else { return .error(AssistantApiFailure(.invalidConfiguration)) }
            return await self.loadPage(cursor)
        }
        paginator.onWillChange = { [weak self] in self?.objectWillChange.send() }
        return paginator
    }()

    var state: PagedList<ShoppingDialog> { paginator.state }

    /// Loaded dialogs in the server order, from the newest to the oldest.
    var dialogs: [ShoppingDialog] { paginator.state.items }

    init(
        api: ShoppingApi,
        access: AssistantAccessManager,
        onLoadFailed: @escaping (AssistantApiFailure) -> Void = { _ in },
        onGuestSessionExpired: @escaping () -> Void
    ) {
        self.api = api
        self.access = access
        self.onLoadFailed = onLoadFailed
        self.onGuestSessionExpired = onGuestSessionExpired
    }

    /// Opens the list anew from the first page.
    func open(_ owner: AssistantAccessOwner, activeThreadId: String?) {
        self.owner = owner
        self.activeThreadId = activeThreadId
        isOpen = true
        paginator.refresh()
    }

    /// Shows the hidden list as it was left; without loaded rows of `owner` opens it anew.
    func reopen(_ owner: AssistantAccessOwner, activeThreadId: String?) {
        guard owner == self.owner, state.isLoaded else {
            open(owner, activeThreadId: activeThreadId)
            return
        }
        self.activeThreadId = activeThreadId
        isOpen = true
    }

    /// Hides the list keeping its rows and scroll position for `reopen`; loading is stopped.
    func hide() {
        isOpen = false
        paginator.cancel()
    }

    /// Closes the list and forgets its rows.
    func close() {
        isOpen = false
        paginator.clear()
    }

    func loadMore() {
        paginator.loadMore()
    }

    func retry() {
        paginator.retry()
    }

    /// Closes the list and forgets its rows, e.g. after the user has changed.
    func clear() {
        isOpen = false
        owner = nil
        activeThreadId = nil
        paginator.clear()
    }

    private func loadPage(_ cursor: String?) async -> PageResult<ShoppingDialog> {
        guard let pageOwner = owner else { return .error(AssistantApiFailure(.invalidConfiguration)) }

        let api = self.api
        let result = await access.execute(pageOwner) { token in
            await api.dialogs(limit: Self.pageSize, cursor: cursor, token: token)
        }

        switch result {
        case let .success(page):
            return .page(page.items, nextCursor: page.nextCursor)

        case let .failure(failure, guestSessionExpired):
            if guestSessionExpired {
                if pageOwner == owner { onGuestSessionExpired() }
                return .invalid(failure)
            }
            if cursor != nil && failure.serverCode == Self.invalidCursor {
                return .invalid(failure)
            }
            if pageOwner == owner { onLoadFailed(failure) }
            return .error(failure)
        }
    }
}

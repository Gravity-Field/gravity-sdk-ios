import Foundation

/// Outcome of loading one page.
internal enum PageResult<Item> {

    /// `nextCursor` is nil on the last page.
    case page([Item], nextCursor: String?)

    case error(AssistantApiFailure)

    /// The cursor or the data behind it is no longer valid; the list is reloaded from the first page.
    case invalid(AssistantApiFailure)
}

internal enum LoadState: Equatable {
    case idle
    case loading
    case failed(AssistantApiFailure)

    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}

/// Loaded rows with separate load states of the first page (`refresh`) and the next one (`append`).
internal struct PagedList<Item> {
    var items: [Item] = []
    var refresh: LoadState = .idle
    var append: LoadState = .idle

    /// Cursor of the next page; nil before the first page and after the last one.
    var nextCursor: String?

    /// Whether the first page has been loaded at least once.
    var isLoaded = false

    var canLoadMore: Bool {
        nextCursor != nil && refresh != .loading && append != .loading
    }
}

/// Cursor pagination: `refresh` starts over from the first page, `loadMore` appends the
/// next one. Rows are merged by `key`; a row seen before keeps its position and takes the newer
/// data. Only the latest load is applied. An invalid result reloads the first page, once in a row.
@MainActor
internal final class CursorPaginator<Item> {

    private(set) var state = PagedList<Item>() {
        willSet { onWillChange?() }
    }

    /// Called before `state` changes.
    var onWillChange: (() -> Void)?

    private let key: (Item) -> AnyHashable
    private let source: (String?) async -> PageResult<Item>

    private var task: Task<Void, Never>?

    /// Load counter; results of superseded loads are dropped.
    private var generation: Int64 = 0

    private var restartedAfterInvalid = false

    init(key: @escaping (Item) -> AnyHashable, source: @escaping (String?) async -> PageResult<Item>) {
        self.key = key
        self.source = source
    }

    /// Drops the rows and loads the first page.
    func refresh() {
        restartedAfterInvalid = false
        reload()
    }

    func loadMore() {
        guard let cursor = state.nextCursor, state.canLoadMore else { return }
        state.append = .loading
        load(cursor)
    }

    /// Repeats the failed load of the first or the next page.
    func retry() {
        if state.refresh.isFailed {
            refresh()
        } else if state.append.isFailed {
            loadMore()
        }
    }

    /// Stops loading; the loaded rows are kept.
    func cancel() {
        task?.cancel()
        task = nil
        generation += 1
        if state.refresh == .loading { state.refresh = .idle }
        if state.append == .loading { state.append = .idle }
    }

    /// Stops loading and drops the rows.
    func clear() {
        cancel()
        state = PagedList()
    }

    private func reload() {
        state = PagedList(refresh: .loading)
        load(nil)
    }

    private func load(_ cursor: String?) {
        task?.cancel()
        generation += 1
        let loadGeneration = generation
        task = Task { [weak self, source] in
            let result = await source(cursor)
            guard let self, loadGeneration == self.generation else { return }
            self.task = nil
            self.apply(cursor, result)
        }
    }

    private func apply(_ cursor: String?, _ result: PageResult<Item>) {
        switch result {
        case let .page(items, nextCursor):
            restartedAfterInvalid = false
            var keys: [AnyHashable] = []
            var rows: [AnyHashable: Item] = [:]
            for item in (cursor == nil ? [] : state.items) + items {
                let itemKey = key(item)
                if rows.updateValue(item, forKey: itemKey) == nil { keys.append(itemKey) }
            }
            state = PagedList(items: keys.compactMap { rows[$0] }, nextCursor: nextCursor, isLoaded: true)

        case let .error(failure):
            fail(cursor, failure)

        case let .invalid(failure):
            if restartedAfterInvalid {
                fail(cursor, failure)
            } else {
                restartedAfterInvalid = true
                reload()
            }
        }
    }

    private func fail(_ cursor: String?, _ failure: AssistantApiFailure) {
        if cursor == nil {
            state.refresh = .failed(failure)
        } else {
            state.append = .failed(failure)
        }
    }
}

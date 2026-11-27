import Foundation

/// Owned by one snackbar; visibility changes do not end its presentation.
@MainActor
internal final class SnackbarTimer {
    private var task: Task<Void, Never>?

    func start(after duration: TimeInterval, onTimeout: @escaping @MainActor () async throws -> Void) {
        guard task == nil else { return }
        task = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
                try Task.checkCancellation()
                try await onTimeout()
            } catch { }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    deinit { task?.cancel() }
}

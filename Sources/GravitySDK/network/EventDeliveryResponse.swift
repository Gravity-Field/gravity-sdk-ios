import Foundation

/// The HTTP answer to one `/event` POST. Every status, including 3xx, reaches
/// the queue as a value so it can classify the outcome itself; only transport
/// failures, cancellation and an invalid address are thrown.
internal struct EventDeliveryResponse: Sendable, Equatable {
    let status: Int
    let body: Data
    /// `Retry-After` header values, empty when the header is absent.
    let retryAfter: [String]
    let contentType: String?

    init(status: Int, body: Data, retryAfter: [String] = [], contentType: String? = nil) {
        self.status = status
        self.body = body
        self.retryAfter = retryAfter
        self.contentType = contentType
    }

    init(_ response: HTTPURLResponse, body: Data) {
        self.init(status: response.statusCode, body: body,
                  retryAfter: [response.value(forHTTPHeaderField: "Retry-After")].compactMap { $0 },
                  contentType: response.value(forHTTPHeaderField: "Content-Type"))
    }

    var isSuccess: Bool { (200...299).contains(status) }
}

/// Refuses every redirect on the `/event` session: `URLSession` would otherwise
/// follow 3xx silently and turn a POST into a GET for 301/302/303. The 3xx
/// response itself is then delivered to the caller.
internal final class EventRedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

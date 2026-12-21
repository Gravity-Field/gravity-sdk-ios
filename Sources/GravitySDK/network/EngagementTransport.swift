import Foundation

/// A successful HTTP acknowledgement, rather than a completed coroutine, releases the local gate.
internal struct EngagementTransport {
    let session: URLSession

    func send(url value: String, headers: [String: String] = [:],
              logRequest: (URLRequest) -> Void = { _ in },
              logResponse: (HTTPURLResponse, Data) -> Void = { _, _ in }) async throws {
        guard let url = Self.url(value),
              ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
            throw NetworkError.invalidURL(value)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.allHTTPHeaderFields = headers
        logRequest(request)
        let data: Data
        let response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch let error as URLError {
            throw NetworkError.transportFailure(error, method: "GET", url: value)
        }
        guard let response = response as? HTTPURLResponse else { throw NetworkError.invalidResponse }
        logResponse(response, data)
        guard (200...299).contains(response.statusCode) else {
            throw NetworkError.httpError(statusCode: response.statusCode, method: "GET", url: value)
        }
        // A WRIMP or engagement 2xx does not wake the offline event queue: impressions
        // delivered in the background would otherwise empty it without its pace.
    }

    /// Encodes characters such as `|`, `{` and spaces after the host. `URL(string:)` rejects them before
    /// iOS 17, and later encodes the parts that are already encoded once more.
    static func url(_ value: String) -> URL? {
        if let url = strictURL(value) { return url }
        if let scheme = value.range(of: "://") {
            let path = value[scheme.upperBound...].firstIndex { "/?#".contains($0) } ?? value.endIndex
            let allowed = CharacterSet.urlQueryAllowed.union(CharacterSet(charactersIn: "%#"))
            if let encoded = value[path...].addingPercentEncoding(withAllowedCharacters: allowed),
               let url = strictURL(value[..<path] + encoded) { return url }
        }
        return URL(string: value)
    }

    static func strictURL(_ value: String) -> URL? {
        if #available(iOS 17.0, *) { return URL(string: value, encodingInvalidCharacters: false) }
        return URL(string: value)
    }

    static func isRetryable(_ error: Error) -> Bool {
        switch error {
        case NetworkError.httpError(let status, _, _): return status == 408 || status == 429 || status >= 500
        case NetworkError.invalidURL: return false
        default: return true
        }
    }
}

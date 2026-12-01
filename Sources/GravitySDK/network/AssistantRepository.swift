import Foundation

private let ASSISTANT_BASE_URL = "https://shopping-assistant-api.gravityfield.ai"
private let GENERATE = "/shopping/generate"
private let GUEST_SESSIONS = "/shopping/guest-sessions"
private let FEEDBACK = "/shopping/feedback"
private let HISTORY = "/shopping/history"
private let DIALOGS = "/shopping/dialogs"

private let serverCodePattern = try! NSRegularExpression(pattern: "^[A-Za-z0-9_.-]{1,64}$")

internal struct ShoppingMessage: Encodable {
    let role: String
    let content: String
}

internal struct ShoppingRuntimeContext: Encodable {
    let tenantId: String
    /// Canonical Gravity uid; also used as the request's `resourceId`.
    let uid: String
    let ctx: PageContext?

    enum CodingKeys: String, CodingKey {
        case tenantId = "tenant_id"
        case uid, ctx
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(tenantId, forKey: .tenantId)
        try container.encode(uid, forKey: .uid)
        try container.encodeIfPresent(ctx, forKey: .ctx)
    }
}

internal struct ShoppingGenerateRequest: Encodable {
    var threadId: String
    let resourceId: String
    let messages: [ShoppingMessage]
    let runtimeContext: ShoppingRuntimeContext
    let trafficType: String?

    init(
        threadId: String,
        resourceId: String,
        messages: [ShoppingMessage],
        runtimeContext: ShoppingRuntimeContext,
        trafficType: String? = nil
    ) {
        self.threadId = threadId
        self.resourceId = resourceId
        self.messages = messages
        self.runtimeContext = runtimeContext
        self.trafficType = trafficType
    }

    enum CodingKeys: String, CodingKey {
        case threadId, resourceId, messages, runtimeContext, trafficType
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(threadId, forKey: .threadId)
        try container.encode(resourceId, forKey: .resourceId)
        try container.encode(messages, forKey: .messages)
        try container.encode(runtimeContext, forKey: .runtimeContext)
        try container.encodeIfPresent(trafficType, forKey: .trafficType)
    }
}

internal struct GuestSessionRequest: Encodable {
    let tenantId: String
    let resourceId: String

    enum CodingKeys: String, CodingKey {
        case tenantId = "tenant_id"
        case resourceId
    }
}

/// Rating of an assistant answer; raw values are the wire names.
internal enum AssistantReaction: String {
    case like
    case dislike
}

internal struct ShoppingHistoryRequest: Encodable {
    let tenantId: String
    let resourceId: String
    let threadId: String
    /// `backward` returns the last `limit` messages.
    let paginationMode: String
    let limit: Int

    enum CodingKeys: String, CodingKey {
        case tenantId = "tenant_id"
        case resourceId, threadId, paginationMode, limit
    }
}

internal struct ShoppingFeedbackRequest: Encodable {
    let tenantId: String
    let resourceId: String
    let threadId: String
    let messageId: String
    let reaction: String

    enum CodingKeys: String, CodingKey {
        case tenantId = "tenant_id"
        case resourceId, threadId, messageId, reaction
    }
}

/// Guest session issued by the Shopping API for one section and uid.
internal struct GuestSession: Equatable, Codable {
    let sessionId: String
    let accessToken: String
    let resourceId: String
}

/// Failed Shopping API call; `status` and `serverCode` are set when the service responded.
internal struct AssistantApiFailure: Equatable {
    let code: AssistantErrorCode
    var status: Int?
    var serverCode: String?

    init(_ code: AssistantErrorCode, status: Int? = nil, serverCode: String? = nil) {
        self.code = code
        self.status = status
        self.serverCode = serverCode
    }

    func toError(_ message: String? = nil) -> AssistantError {
        AssistantError(code: code, message: message, httpStatus: status, serverCode: serverCode)
    }
}

internal enum AssistantApiResult<Value> {
    case success(Value)
    case failure(AssistantApiFailure)
}

extension AssistantApiResult: Equatable where Value: Equatable {}

/// Shopping API calls used by the assistant. A cancelled call fails with `network`.
internal protocol ShoppingApi: AnyObject {

    func generate(_ request: ShoppingGenerateRequest, token: String) async -> AssistantApiResult<ShoppingGenerateResponse>

    func registerGuest(tenantId: String, resourceId: String) async -> AssistantApiResult<GuestSession>

    /// Saves a rating; returns the reaction stored by the service.
    func feedback(_ request: ShoppingFeedbackRequest, token: String) async -> AssistantApiResult<AssistantReaction>

    func history(_ request: ShoppingHistoryRequest, token: String) async -> AssistantApiResult<ShoppingHistory>

    /// Dialogs of the guest session behind `token`; `cursor` selects the next page.
    func dialogs(limit: Int, cursor: String?, token: String) async -> AssistantApiResult<ShoppingDialogsPage>
}

/// HTTP client for the Shopping Assistant API. Requests are sent without the Gravity API key.
internal final class AssistantRepository: ShoppingApi {

    static let instance = AssistantRepository()

    private static let TAG = "AssistantRepository"

    /// Dedicated session with a two-minute request and resource timeout. Created eagerly:
    /// requests come from several actors at once.
    private let urlSession: URLSession

    private init() {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 120
        urlSession = URLSession(configuration: configuration)
    }

    /// Requires a `response` object; an empty `contents` is a valid response.
    func generate(_ request: ShoppingGenerateRequest, token: String) async -> AssistantApiResult<ShoppingGenerateResponse> {
        await send("generate", method: "POST", path: GENERATE, body: request, token: token) { json in
            json["response"]?.objectValue == nil ? nil : ShoppingGenerateResponse.fromJson(json)
        }
    }

    func registerGuest(tenantId: String, resourceId: String) async -> AssistantApiResult<GuestSession> {
        let body = GuestSessionRequest(tenantId: tenantId, resourceId: resourceId)
        return await send("guest session", method: "POST", path: GUEST_SESSIONS, body: body, token: nil) {
            parseGuestSession($0, resourceId: resourceId)
        }
    }

    /// A reaction missing from the response means the requested one was stored.
    func feedback(_ request: ShoppingFeedbackRequest, token: String) async -> AssistantApiResult<AssistantReaction> {
        await send("feedback", method: "PUT", path: FEEDBACK, body: request, token: token) { json in
            json["reaction"]?.stringValue.flatMap(AssistantReaction.init(rawValue:))
                ?? AssistantReaction(rawValue: request.reaction)
        }
    }

    func history(_ request: ShoppingHistoryRequest, token: String) async -> AssistantApiResult<ShoppingHistory> {
        await send("history", method: "POST", path: HISTORY, body: request, token: token) {
            ShoppingHistory.fromJson($0)
        }
    }

    func dialogs(limit: Int, cursor: String?, token: String) async -> AssistantApiResult<ShoppingDialogsPage> {
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        return await send("dialogs", method: "GET", path: DIALOGS, body: nil as Data?, token: token, query: query) {
            ShoppingDialogsPage.fromJson($0)
        }
    }

    /// Sends a request and parses a 2xx body; `parse` returns nil for a body that breaks the contract.
    private func send<Body: Encodable, Value>(
        _ name: String,
        method: String,
        path: String,
        body: Body?,
        token: String?,
        query: [URLQueryItem] = [],
        parse: (JSONValue) -> Value?
    ) async -> AssistantApiResult<Value> {
        do {
            var components = URLComponents(string: ASSISTANT_BASE_URL + path)
            if !query.isEmpty { components?.queryItems = query }
            guard let url = components?.url else {
                return failure(name, AssistantApiFailure(.invalidResponse), "bad url")
            }

            var urlRequest = URLRequest(url: url)
            // URLRequest has its own 60 s default timeout; keep it in sync with the session.
            urlRequest.timeoutInterval = 120
            urlRequest.httpMethod = method
            if let token { urlRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            if let body {
                urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
                urlRequest.httpBody = try JSONEncoder().encode(body)
            }

            logHttpRequest(request: urlRequest)

            let (data, response) = try await urlSession.data(for: urlRequest)

            guard let httpResponse = response as? HTTPURLResponse else {
                return failure(name, AssistantApiFailure(.invalidResponse), "no http response")
            }

            logHttpResponse(response: httpResponse, method: method)

            let status = httpResponse.statusCode
            guard (200...299).contains(status) else {
                return failure(name, AssistantApiFailure(statusCode(status), status: status, serverCode: parseServerCode(data)))
            }

            guard let json = try? JSONDecoder().decode(JSONValue.self, from: data), let value = parse(json) else {
                return failure(name, AssistantApiFailure(.invalidResponse, status: status))
            }
            return .success(value)
        } catch let error as URLError where error.code == .cancelled {
            return .failure(AssistantApiFailure(.network))
        } catch is CancellationError {
            return .failure(AssistantApiFailure(.network))
        } catch let error as URLError {
            let code: AssistantErrorCode = error.code == .timedOut ? .timeout : .network
            return failure(name, AssistantApiFailure(code), "URLError \(error.code.rawValue)")
        } catch {
            return failure(name, AssistantApiFailure(.invalidResponse), String(describing: type(of: error)))
        }
    }

    private func statusCode(_ status: Int) -> AssistantErrorCode {
        switch status {
        case 401, 403: return .unauthorized
        case 429: return .rateLimited
        case 500...: return .server
        default: return .invalidResponse
        }
    }

    private func logHttpRequest(request: URLRequest) {
        let endpoint = ReportSanitizer.sanitizeUrls(request.url?.absoluteString ?? "nil")
        var message = "REQUEST: \(endpoint)\nMETHOD: \(request.httpMethod ?? "nil")"
        if request.value(forHTTPHeaderField: "Authorization") != nil { message += "\nAuthorization: [redacted]" }
        GravityLogger.d(prefix: "HTTP", message)
    }

    private func logHttpResponse(response: HTTPURLResponse, method: String) {
        let endpoint = ReportSanitizer.sanitizeUrls(response.url?.absoluteString ?? "nil")
        GravityLogger.d(prefix: "HTTP", "RESPONSE: \(response.statusCode)\nMETHOD: \(method)\nFROM: \(endpoint)")
    }

    private func failure<Value>(
        _ name: String,
        _ failure: AssistantApiFailure,
        _ reason: String? = nil
    ) -> AssistantApiResult<Value> {
        let details = [failure.status.map { "status \($0)" }, failure.serverCode, reason]
            .compactMap { $0 }
            .joined(separator: ", ")
        GravityLogger.e(Self.TAG, "\(name) failed with \(failure.code): \(details)")
        return .failure(failure)
    }
}

/// Checks the registration response: session id, non-empty Bearer token and the requested resourceId.
internal func parseGuestSession(_ body: JSONValue, resourceId: String) -> GuestSession? {
    guard let sessionId = body["sessionId"]?.stringValue?.nonBlank,
          let accessToken = body["accessToken"]?.stringValue?.nonBlank,
          body["tokenType"]?.stringValue?.lowercased() == "bearer",
          body["resourceId"]?.stringValue == resourceId
    else { return nil }
    return GuestSession(sessionId: sessionId, accessToken: accessToken, resourceId: resourceId)
}

/// Error code from an error body: `code`, `error.code` or a string `error`.
internal func parseServerCode(_ body: Data) -> String? {
    guard let json = try? JSONDecoder().decode(JSONValue.self, from: body) else { return nil }
    let code = json["code"]?.stringValue
        ?? json["error"]?["code"]?.stringValue
        ?? json["error"]?.stringValue
    guard let code else { return nil }
    let range = NSRange(code.startIndex..., in: code)
    return serverCodePattern.firstMatch(in: code, range: range) == nil ? nil : code
}

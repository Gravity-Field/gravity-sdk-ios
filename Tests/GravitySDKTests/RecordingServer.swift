import Foundation
import Network

/// Local HTTP server for wire-level tests: records every request body and
/// answers /visit and /event with `campaigns`, everything else with an empty
/// content list. Every answer carries `responseUser`.
final class RecordingServer: @unchecked Sendable {
    struct Request {
        let path: String
        let body: [String: Any]
        /// Exact request body bytes as received on the wire.
        var rawBody = Data()
        var method: String = ""
        var headers: [String: String] = [:]
    }

    struct Response {
        var json: [String: Any]
        var status = 200
        var delay: TimeInterval = 0
        var rawBody: Data? = nil
        var sendAfter: DispatchGroup? = nil
        var disconnect = false
        /// Extra response headers; a `Content-Type` here replaces the JSON default.
        var headers: [String: String] = [:]
    }

    private var requestObserver: ((Request) -> Void)?
    private var requestWaiters: [UUID: (count: Int, continuation: CheckedContinuation<[Request], Never>)] = [:]

    /// Called on the server queue; observers should signal expectations, not query this server.
    func observeRequests(_ observer: ((Request) -> Void)?) {
        queue.sync { requestObserver = observer }
    }

    private var responseHandler: ((Request) -> Response)?

    func setResponseHandler(_ handler: @escaping (Request) -> Response) {
        queue.sync { responseHandler = handler }
    }

    private let queue = DispatchQueue(label: "RecordingServer")
    private let listener: NWListener
    private var requests: [Request] = []
    private var holdNext = false
    private var heldStatusCode = 200
    private var held: [(NWConnection, Data)] = []
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var deferredChooses: [(NWConnection, Request)] = []
    var deferChooses = false

    func deliverChoose(at index: Int, json: [String: Any]) {
        queue.sync {
            guard deferredChooses.indices.contains(index) else { return }
            let (connection, request) = deferredChooses[index]
            respond(connection, request: request, supplied: Response(json: json))
        }
    }

    // Accessed only on `queue`
    private var campaigns: [[String: Any]] = []
    private var content: [[String: Any]] = []
    private var responseUser: [String: Any] = ["uid": "server-uid", "ses": "server-ses"]

    private(set) var url = ""

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws {
        let url: String = try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            listener.stateUpdateHandler = { [weak listener] state in
                guard !resumed else { return }
                switch state {
                case .ready:
                    resumed = true
                    continuation.resume(returning: "http://127.0.0.1:\(listener?.port?.rawValue ?? 0)")
                case .failed(let error):
                    resumed = true
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            listener.start(queue: queue)
        }
        self.url = url
    }

    func stop() {
        listener.cancel()
        queue.sync {
            connections.values.forEach { $0.cancel() }
            connections.removeAll()
        }
    }

    func reset(campaigns: [[String: Any]] = [], content: [[String: Any]] = [], responseUser: [String: Any] = ["uid": "server-uid", "ses": "server-ses"]) {
        queue.sync {
            requests.removeAll()
            responseHandler = nil
            self.campaigns = campaigns
            self.content = content
            self.responseUser = responseUser
        }
    }

    /// Hold one fully constructed answer so tests can change identity before it arrives.
    func holdNextResponse(statusCode: Int = 200) {
        queue.sync {
            holdNext = true
            heldStatusCode = statusCode
        }
    }

    func releaseHeldResponses() {
        queue.sync {
            let responses = held
            held.removeAll()
            for (connection, data) in responses { send(connection, data: data) }
        }
    }

    var recorded: [Request] {
        queue.sync { requests }
    }

    /// Resumes directly from request receipt, with a bounded timeout for negative cases.
    func waitFor(_ count: Int, timeout: TimeInterval = 10) async -> [Request] {
        await withCheckedContinuation { continuation in
            queue.async {
                if self.requests.count >= count { continuation.resume(returning: self.requests); return }
                let id = UUID()
                self.requestWaiters[id] = (count, continuation)
                self.queue.asyncAfter(deadline: .now() + timeout) {
                    self.requestWaiters.removeValue(forKey: id)?.continuation.resume(returning: self.requests)
                }
            }
        }
    }

    private func handle(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.connections[id] = nil
            default:
                break
            }
        }
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let request = Self.parse(buffer) {
                self.requests.append(request)
                let ready = self.requestWaiters.filter { self.requests.count >= $0.value.count }
                for (id, waiter) in ready {
                    self.requestWaiters.removeValue(forKey: id)
                    waiter.continuation.resume(returning: self.requests)
                }
                self.requestObserver?(request)
                self.respond(connection, request: request)
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                self.receive(connection, buffer: buffer)
            }
        }
    }

    private static func parse(_ buffer: Data) -> Request? {
        guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buffer[..<headerEnd.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        let contentLength = lines
            .first { $0.lowercased().hasPrefix("content-length:") }
            .flatMap { Int($0.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces)) }
            ?? 0
        guard buffer.count - headerEnd.upperBound >= contentLength else { return nil }
        let parts = lines.first?.split(separator: " ") ?? []
        let path = parts.count > 1 ? String(parts[1]) : ""
        let bodyData = buffer[headerEnd.upperBound..<(headerEnd.upperBound + contentLength)]
        let body = (try? JSONSerialization.jsonObject(with: Data(bodyData))) as? [String: Any] ?? [:]
        let headers = lines.dropFirst().reduce(into: [String: String]()) { result, line in
            let pair = line.split(separator: ":", maxSplits: 1)
            if pair.count == 2 { result[pair[0].lowercased()] = pair[1].trimmingCharacters(in: .whitespaces) }
        }
        return Request(path: path, body: body, rawBody: Data(bodyData), method: parts.first.map(String.init) ?? "", headers: headers)
    }

    private func respond(_ connection: NWConnection, request: Request, supplied: Response? = nil) {
        if deferChooses && request.path.hasSuffix("/choose") && supplied == nil {
            deferredChooses.append((connection, request)); return
        }
        let path = request.path
        var json: [String: Any] = ["user": responseUser]
        if path.hasSuffix("/visit") || path.hasSuffix("/event") {
            json["campaigns"] = campaigns
        } else {
            json["data"] = content
        }
        let answer = supplied ?? responseHandler?(request) ?? Response(json: json)
        if answer.disconnect {
            connection.cancel()
            return
        }
        let body = answer.rawBody ?? (try? JSONSerialization.data(withJSONObject: answer.json)) ?? Data()
        let statusCode = holdNext ? heldStatusCode : answer.status
        var headers = answer.headers
        if !headers.keys.contains(where: { $0.lowercased() == "content-type" }) { headers["Content-Type"] = "application/json" }
        let extra = headers.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)\r\n" }.joined()
        var response = Data(
            ("HTTP/1.1 \(statusCode) Response\r\n"
                + extra
                + "Content-Length: \(body.count)\r\n"
                + "Connection: close\r\n\r\n").utf8
        )
        response.append(body)
        let bytes = response
        let send = {
            self.queue.asyncAfter(deadline: .now() + answer.delay) {
                self.send(connection, data: bytes)
            }
        }
        if holdNext {
            holdNext = false
            held.append((connection, response))
        } else if let sendAfter = answer.sendAfter { sendAfter.notify(queue: queue, execute: send) }
        else { send() }
    }

    private func send(_ connection: NWConnection, data: Data) {
        connection.send(content: data, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

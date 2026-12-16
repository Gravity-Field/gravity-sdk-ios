import Foundation
import Network

/// A loopback endpoint backed only by the bundled campaign fixture.
final class TooltipDemoServer {
    private let queue = DispatchQueue(label: "TooltipDemoServer")
    private var listener: NWListener?
    private var baseURL = ""
    private let campaigns: [String: Any]
    private let visit = UUID().uuidString
    private var requests: [String: Int] = [:]
    private let chooseCountDidChange: (String, Int) -> Void

    init(chooseCountDidChange: @escaping (String, Int) -> Void = { _, _ in }) throws {
        self.chooseCountDidChange = chooseCountDidChange
        let url = Bundle.main.url(forResource: "tooltip-demo", withExtension: "json")!
        campaigns = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    }

    func start() async throws -> String {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            connection.start(queue: self.queue)
            self.receive(connection, accumulated: Data())
        }
        return try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            listener.stateUpdateHandler = { [weak self] state in
                guard !resumed else { return }
                switch state {
                case .ready:
                    resumed = true
                    let url = "http://127.0.0.1:\(listener.port!.rawValue)"
                    self?.baseURL = url
                    continuation.resume(returning: url)
                case .failed(let error):
                    resumed = true
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    private func receive(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1_048_576) { [weak self] data, _, complete, error in
            guard let self, error == nil else { connection.cancel(); return }
            var bytes = accumulated
            bytes.append(data ?? Data())
            guard let boundary = bytes.range(of: Data("\r\n\r\n".utf8)),
                  let header = String(data: bytes[..<boundary.lowerBound], encoding: .utf8) else {
                if complete { connection.cancel() } else { self.receive(connection, accumulated: bytes) }
                return
            }
            let length = header.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces)) } ?? 0
            guard bytes.count - boundary.upperBound >= length else {
                if complete { connection.cancel() } else { self.receive(connection, accumulated: bytes) }
                return
            }
            let request = (try? JSONSerialization.jsonObject(with: bytes[boundary.upperBound...])) as? [String: Any] ?? [:]
            // A fixture must not replace the real backend's cached user/session.
            var response: [String: Any] = ["user": request["user"] ?? [:], "campaigns": []]
            if header.hasPrefix("POST /choose ") {
                response["data"] = (request["data"] as? [[String: Any]] ?? []).map { item -> [String: Any] in
                    let selector = item["selector"] as? String ?? ""
                    self.requests[selector, default: 0] += 1
                    print("Tooltip fixture /choose selector=\(selector) count=\(self.requests[selector, default: 0])")
                    self.chooseCountDidChange(selector, self.requests[selector, default: 0])
                    let fixture = selector == "local-same-anchor-replacement" && self.requests[selector, default: 0] > 1 ? "local-replacement" : selector
                    guard var campaign = self.campaigns[fixture] as? [String: Any] else {
                        return ["selector": selector, "payload": []]
                    }
                    // A new visit must not inherit the previous visit's impression fence.
                    campaign["campaignId"] = "\(fixture)-\(self.visit)"
                    campaign["contents"] = (campaign["contents"] as? [[String: Any]] ?? []).map { value -> [String: Any] in
                        var content = value
                        content["events"] = (value["events"] as? [[String: Any]] ?? []).map { value -> [String: Any] in
                            var event = value
                            event["urls"] = (value["urls"] as? [String] ?? []).map { self.baseURL + $0 }
                            return event
                        }
                        return content
                    }
                    return ["selector": selector, "payload": [campaign]]
                }
            }
            let body = (try? JSONSerialization.data(withJSONObject: response)) ?? Data("{}".utf8)
            var result = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
            result.append(body)
            connection.send(content: result, completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    func stop() {
        listener?.stateUpdateHandler = nil; listener?.newConnectionHandler = nil
        listener?.cancel(); listener = nil
    }
    deinit { listener?.stateUpdateHandler = nil; listener?.cancel() }
}

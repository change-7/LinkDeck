import Foundation
import Network

struct LinkDeckHTTPRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data

    enum ParseResult {
        case incomplete
        case rejected(Int)
        case complete(LinkDeckHTTPRequest)
    }

    static func parse(_ data: Data) -> ParseResult {
        guard data.count <= 1_048_576 else { return .rejected(413) }
        guard let separator = data.range(of: Data("\r\n\r\n".utf8)) else {
            return data.count > 16_384 ? .rejected(431) : .incomplete
        }
        guard separator.lowerBound <= 16_384,
              let head = String(data: data[..<separator.lowerBound], encoding: .utf8) else { return .rejected(400) }
        let lines = head.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count == 3, parts[2] == "HTTP/1.1" else { return .rejected(400) }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return .rejected(400) }
            let key = line[..<colon].lowercased()
            guard !key.isEmpty, headers[key] == nil else { return .rejected(400) }
            headers[key] = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        }
        guard headers["transfer-encoding"] == nil,
              let length = Int(headers["content-length"] ?? "0"), length >= 0, length <= 1_000_000 else { return .rejected(400) }
        let body = Data(data[separator.upperBound...])
        guard body.count >= length else { return .incomplete }
        guard body.count == length else { return .rejected(400) }
        return .complete(LinkDeckHTTPRequest(method: String(parts[0]), path: String(parts[1]), headers: headers, body: body))
    }

    func authorizationStatus(token: String) -> Int? {
        guard headers["authorization"] == "Bearer " + token else { return 401 }
        guard headers["origin"] == nil else { return 403 }
        guard let host = headers["host"], host.hasPrefix("127.0.0.1:") else { return 403 }
        guard path == "/mcp" else { return 404 }
        guard method == "POST" else { return 405 }
        guard headers["content-type"]?.lowercased().hasPrefix("application/json") == true else { return 415 }
        return nil
    }
}

@MainActor
final class LinkDeckMCPServer {
    private let log: LinkDeckDiagnosticLog
    private let connectionTimeout: Duration
    let token = UUID().uuidString + UUID().uuidString
    private var listener: NWListener?
    private var connections: [UUID: NWConnection] = [:]
    private var timeouts: [UUID: Task<Void, Never>] = [:]
    private var handlers: [UUID: Task<Void, Never>] = [:]
    private var startup: CheckedContinuation<URL, any Error>?
    var handle: ((Data) async -> (status: Int, body: Data))?
    var instructionsProvider: (() -> (value: CustomInstructions, revision: UUID))?
    private let instructionsGate = LinkDeckInstructionsGate()
    var onFailure: (() -> Void)?
    var onRequestRejected: ((String) -> Void)?

    init(log: LinkDeckDiagnosticLog = .shared, connectionTimeout: Duration = .seconds(15)) {
        self.log = log
        self.connectionTimeout = connectionTimeout
    }

    func start() async throws -> URL {
        guard listener == nil else { throw POSIXError(.EALREADY) }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            Task { @MainActor in
                guard let self, let listener, self.listener === listener else { connection.cancel(); return }
                self.accept(connection)
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            startup = continuation
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                Task { @MainActor in
                    guard let self, let listener, self.listener === listener else { return }
                    switch state {
                    case .ready:
                        if let port = self.listener?.port,
                           let url = URL(string: "http://127.0.0.1:\(port.rawValue)/mcp") {
                            self.log.record("server.ready")
                            self.startup?.resume(returning: url)
                            self.startup = nil
                        }
                    case .failed(let error):
                        self.log.record("server.failed", code: (error as NSError).code)
                        self.startup?.resume(throwing: error)
                        self.startup = nil
                        self.onFailure?()
                        self.stop()
                    case .cancelled:
                        self.startup?.resume(throwing: CancellationError())
                        self.startup = nil
                    default: break
                    }
                }
            }
            listener.start(queue: .main)
        }
    }

    func stop() {
        if listener != nil { log.record("server.stopped", code: connections.count) }
        startup?.resume(throwing: CancellationError())
        startup = nil
        listener?.cancel()
        listener = nil
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        for timeout in timeouts.values { timeout.cancel() }
        timeouts.removeAll()
        for handler in handlers.values { handler.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        let detachedHandlers = handlers.keys.filter { connections[$0] == nil }.count
        guard listener != nil, connections.count + detachedHandlers < 16 else {
            log.record("request.rejected", outcome: "connection_limit")
            connection.cancel(); return
        }
        let id = UUID()
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                Task { @MainActor in self?.close(id) }
            }
        }
        log.record("connection.accepted", requestID: id.uuidString)
        timeouts[id] = Task { [weak self, connectionTimeout] in
            try? await Task.sleep(for: connectionTimeout)
            guard !Task.isCancelled else { return }
            self?.log.record("request.timeout", requestID: id.uuidString, outcome: "connection_deadline")
            self?.close(id)
        }
        connection.start(queue: .main)
        receive(connection, id: id, buffer: Data())
    }

    private func receive(_ connection: NWConnection, id: UUID, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            Task { @MainActor in
                guard let self, self.connections[id] != nil else { return }
                var next = buffer
                if let data { next.append(data) }
                switch LinkDeckHTTPRequest.parse(next) {
                case .incomplete:
                    if complete || error != nil {
                        self.log.record("request.incomplete", requestID: id.uuidString, code: error.map { ($0 as NSError).code })
                        self.close(id)
                    }
                    else { self.receive(connection, id: id, buffer: next) }
                case .rejected(let status):
                    self.log.record("request.rejected", requestID: id.uuidString, code: status)
                    let head = String(decoding: next.prefix(16_384), as: UTF8.self).components(separatedBy: "\r\n\r\n")[0]
                    let framing = head.components(separatedBy: "\r\n").filter {
                        let line = $0.lowercased()
                        return line.hasPrefix("transfer-encoding:") || line.hasPrefix("content-length:")
                    }.joined(separator: ", ")
                    self.onRequestRejected?("HTTP \(status): \(framing)")
                    self.respond(connection, id: id, status: status, body: Data())
                case .complete(let request):
                    if let status = request.authorizationStatus(token: self.token) {
                        self.log.record("request.rejected", requestID: id.uuidString, code: status)
                        self.onRequestRejected?("HTTP \(status), MCP \(request.headers["mcp-protocol-version"] ?? "unspecified")")
                        self.respond(connection, id: id, status: status, body: Data())
                    } else if let handle = self.handle {
                        self.dispatch(request, on: connection, id: id, handle: handle)
                    } else { self.respond(connection, id: id, status: 503, body: Data()) }
                }
            }
        }
    }

    private func dispatch(_ request: LinkDeckHTTPRequest, on connection: NWConnection, id: UUID,
                          handle: @escaping (Data) async -> (status: Int, body: Data)) {
        handlers[id] = Task { [weak self] in
            guard let self else { return }
            defer { self.handlers.removeValue(forKey: id) }
            guard !Task.isCancelled else { return }
            let started = ContinuousClock.now
            let body = request.body
            let metadata = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
            let method = metadata?["method"] as? String
            let tool = (metadata?["params"] as? [String: Any])?["name"] as? String
            self.log.record("request.started", requestID: id.uuidString, method: method, tool: tool)
            let transport = LinkDeckMCPTransport(headers: request.headers, request: metadata)
            let response: LinkDeckMCPTransport.Response
            if let rejected = transport.rejection {
                response = rejected
            } else {
                response = await LinkDeckRequestContext.$id.withValue(id.uuidString) {
                    transport.response(await self.forward(body, handle: handle))
                }
            }
            let elapsed = started.duration(to: .now).components
            self.log.record("request.completed", requestID: id.uuidString, method: method, tool: tool,
                outcome: self.connections[id] == nil ? "late_response" : LinkDeckDiagnosticLog.responseOutcome(response.body, httpStatus: response.status),
                code: response.status, elapsedMS: Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000))
            self.respond(connection, id: id, status: response.status, body: response.body, tool: tool)
        }
    }

    private func forward(_ body: Data, handle: (Data) async -> (status: Int, body: Data)) async -> (status: Int, body: Data) {
        if let preferences = instructionsProvider?() {
            return await instructionsGate.response(to: body,
                instructions: preferences.value, revision: preferences.revision, forward: handle)
        }
        return await handle(body)
    }

    private func respond(_ connection: NWConnection, id: UUID, status: Int, body: Data, tool: String? = nil) {
        guard connections[id] != nil else { return }
        let labels = [200: "OK", 202: "Accepted", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden",
                      404: "Not Found", 405: "Method Not Allowed", 413: "Content Too Large",
                      415: "Unsupported Media Type", 431: "Request Header Fields Too Large", 503: "Service Unavailable"]
        var response = Data("HTTP/1.1 \(status) \(labels[status] ?? "Error")\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n".utf8)
        response.append(body)
        let sendStarted = ContinuousClock.now
        connection.send(content: response, completion: .contentProcessed { [weak self] error in
            Task { @MainActor in
                self?.log.recordTiming("timing.http.send", since: sendStarted, requestID: id.uuidString)
                self?.log.record("response.sent", requestID: id.uuidString,
                    outcome: error == nil ? "success" : "send_failed", code: error.map { ($0 as NSError).code })
                self?.close(id)
                if error == nil, status == 200, let self {
                    await self.returnChatViewToStandby(tool: tool, body: body, requestID: id)
                }
            }
        })
    }

    private func returnChatViewToStandby(tool: String?, body: Data, requestID: UUID) async {
        let prefix = "linkdeck_app_chat_view_plus__"
        guard let tool, tool.hasPrefix(prefix),
              let reply = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let result = reply["result"] as? [String: Any], result["isError"] as? Bool != true,
              let payload = result["structuredContent"] as? [String: Any] else { return }

        let answers: [String: [String: Any]]
        switch String(tool.dropFirst(prefix.count)) {
        case "chat_view_task_status":
            answers = payload["providerResults"] as? [String: [String: Any]] ?? ["chatgpt": payload]
        case "gemini_view_task_status":
            answers = ["gemini": payload]
        default:
            return
        }

        for (provider, answer) in answers {
            guard let port = ["chatgpt": 18465, "gemini": 18455][provider],
                  answer["status"] as? String == "completed",
                  let text = answer["answer"] as? String, !text.isEmpty,
                  answer["webViewRetained"] as? Bool == true,
                  let id = (answer["taskId"] as? String).flatMap(UUID.init(uuidString:)),
                  let url = URL(string: "http://127.0.0.1:\(port)/api/tasks/\(id.uuidString)/return-to-standby") else { continue }
            var request = URLRequest(url: url, timeoutInterval: 3)
            request.httpMethod = "POST"
            request.httpBody = Data("{}".utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                let receipt = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                log.record("chat_view.standby", requestID: requestID.uuidString, app: provider,
                           taskID: id.uuidString, outcome: receipt?["disposition"] as? String,
                           code: (response as? HTTPURLResponse)?.statusCode)
            } catch {
                log.record("chat_view.standby", requestID: requestID.uuidString, app: provider,
                           taskID: id.uuidString, outcome: "request_failed", code: (error as NSError).code)
            }
        }
    }

    private func close(_ id: UUID) {
        connections.removeValue(forKey: id)?.cancel()
        timeouts.removeValue(forKey: id)?.cancel()
        handlers[id]?.cancel()
    }
}

import Foundation
import Network

private protocol ProviderReplyStream {
    mutating func begin() throws -> Data
    mutating func consume(_ chunk: RPCObject) throws -> Data
    mutating func finish() throws -> Data
    mutating func fail(_ message: String) -> Data
}

extension GeminiResponse: ProviderReplyStream {}
extension ProviderChatResponse: ProviderReplyStream {}
extension AnthropicReply: ProviderReplyStream {}

/// A loopback-only, authenticated bridge between Codex Responses and the
/// selected provider's API. The upstream key never leaves this process.
final class ProviderTransport: @unchecked Sendable {
    let token = UUID().uuidString + UUID().uuidString

    private let kind: ProviderKind
    private let key: String
    private let upstream: URL
    private let models: [String: ProviderModel]
    private let client = GeminiAPI.session(timeout: 90)
    private let listener: NWListener
    private let queue = DispatchQueue(label: "api-workbench.provider-transport", qos: .userInitiated)
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    private init(kind: ProviderKind, key: String, upstream: URL, models: [ProviderModel]) throws {
        self.kind = kind
        self.key = key
        self.upstream = upstream
        self.models = Dictionary(uniqueKeysWithValues: models.map { ($0.id, $0) })
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    static func start(kind: ProviderKind, key: String, upstream: URL, models: [ProviderModel]) async throws -> (
        ProviderTransport, URL
    ) {
        let transport = try ProviderTransport(kind: kind, key: key, upstream: upstream, models: models)
        do {
            let port = try await withTaskCancellationHandler {
                try await transport.listen()
            } onCancel: {
                transport.close()
            }
            try Task.checkCancellation()
            return (transport, URL(string: "http://127.0.0.1:\(port)")!)
        } catch {
            transport.close()
            throw error
        }
    }

    private func listen() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.listener.stateUpdateHandler = nil
                    if let port = self.listener.port {
                        continuation.resume(returning: port.rawValue)
                    } else {
                        continuation.resume(throwing: WorkbenchError("Unable to open the local provider connection."))
                    }
                case .waiting(let error), .failed(let error):
                    self.listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                case .cancelled:
                    self.listener.stateUpdateHandler = nil
                    continuation.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else {
                    connection.cancel()
                    return
                }
                self.accept(connection)
            }
            listener.start(queue: queue)
        }
    }

    func close() {
        listener.cancel()
        client.invalidateAndCancel()
        queue.async { [weak self] in
            guard let self else { return }
            for connection in connections.values {
                connection.cancel()
            }
        }
    }

    deinit {
        listener.cancel()
        client.invalidateAndCancel()
    }

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        let task = Task.detached { [self] in
            await serve(connection)
            connection.cancel()
        }
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                task.cancel()
                self?.connections.removeValue(forKey: id)
                connection.stateUpdateHandler = nil
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func serve(_ connection: NWConnection) async {
        do {
            let body = try await readRequest(connection)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, complete, error in
                if complete || error != nil { connection.cancel() }
            }
            guard let object = try JSONSerialization.jsonObject(with: body) as? RPCObject,
                let modelID = object["model"] as? String, let model = models[modelID]
            else {
                throw HTTPFailure(status: 400, message: "Select a model configured for this provider.")
            }
            let (request, reply) = try translate(object, model: model)
            let (bytes, response) = try await client.bytes(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 502
            if status != 200 {
                let detail = try await errorDetail(from: bytes)
                throw HTTPFailure(
                    status: status,
                    message: [
                        kind == .gemini ? GeminiAPI.message(for: status) : "\(kind.title) · HTTP \(status)", detail,
                    ].filter { !$0.isEmpty }.joined(separator: " "))
            }
            try await send(
                Data(
                    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
                        .utf8),
                to: connection)
            await relay(bytes, initial: reply, to: connection)
        } catch is CancellationError {
            return
        } catch let error as HTTPFailure {
            try? await sendError(error.message, status: error.status, to: connection)
        } catch let error as WorkbenchError {
            try? await sendError(error.localizedDescription, status: 400, to: connection)
        } catch {
            try? await sendError("\(kind.title) · \(error.localizedDescription)", status: 502, to: connection)
        }
    }

    private func translate(_ object: RPCObject, model: ProviderModel) throws -> (URLRequest, any ProviderReplyStream) {
        var request: URLRequest
        let reply: any ProviderReplyStream
        let payload: RPCObject
        if kind == .gemini {
            let translated = try GeminiRequest(object, model: model)
            var url = URLComponents(
                url: upstream.appendingPathComponent("models").appendingPathComponent(
                    model.id + ":streamGenerateContent"), resolvingAgainstBaseURL: false)!
            url.queryItems = [.init(name: "alt", value: "sse")]
            request = GeminiAPI.request(at: url.url!, key: key)
            payload = translated.payload
            reply = GeminiResponse(translated)
        } else {
            let translated = try ProviderChatRequest(object, model: model, kind: kind)
            if kind == .anthropic {
                request = URLRequest(url: upstream.appendingPathComponent("messages"))
                request.setValue(key, forHTTPHeaderField: "x-api-key")
                request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
                payload = try AnthropicMessages.payload(translated)
                reply = AnthropicReply(translated)
            } else {
                request = URLRequest(url: upstream.appendingPathComponent("chat/completions"))
                request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
                payload = translated.payload
                reply = ProviderChatResponse(translated)
            }
        }
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        return (request, reply)
    }

    private func relay(_ bytes: URLSession.AsyncBytes, initial: any ProviderReplyStream, to connection: NWConnection)
        async
    {
        var reply = initial
        do {
            try await send(reply.begin(), to: connection)
            var event = ""
            for try await line in bytes.lines where line.hasPrefix("data:") {
                let field = line.dropFirst(5)
                if field.trimmingCharacters(in: .whitespaces) == "[DONE]" { break }
                if !event.isEmpty { event.append("\n") }
                event.append(contentsOf: field)
                guard event.utf8.count < 8 * 1024 * 1024 else {
                    throw WorkbenchError("Provider stream event exceeds the supported size.")
                }
                if let chunk = try? JSONSerialization.jsonObject(with: Data(event.utf8)) as? RPCObject {
                    let update = try reply.consume(chunk)
                    if !update.isEmpty { try await send(update, to: connection) }
                    event.removeAll(keepingCapacity: true)
                }
            }
            guard event.isEmpty else { throw WorkbenchError("Invalid provider stream event.") }
            try await send(reply.finish(), to: connection)
        } catch is CancellationError {
            return
        } catch {
            try? await send(reply.fail(safe(error.localizedDescription)), to: connection)
        }
    }

    private struct HTTPFailure: Error {
        let status: Int
        let message: String
    }

    private func readRequest(_ connection: NWConnection) async throws -> Data {
        var buffer = Data()
        let separator = Data("\r\n\r\n".utf8)
        while buffer.range(of: separator) == nil {
            buffer.append(try await receive(from: connection))
            if buffer.count > 128 * 1024 { throw HTTPFailure(status: 413, message: "请求头过大。") }
        }
        guard let end = buffer.range(of: separator),
            let header = String(data: buffer[..<end.lowerBound], encoding: .utf8)
        else {
            throw HTTPFailure(status: 400, message: "无效的 HTTP 请求。")
        }
        let lines = header.components(separatedBy: "\r\n")
        let target = lines.first?.split(separator: " ") ?? []
        guard target.count == 3, target[0] == "POST", target[1].split(separator: "?").first == "/responses" else {
            throw HTTPFailure(status: 404, message: "Invalid local provider endpoint.")
        }
        var fields: [String: String] = [:]
        for line in lines.dropFirst() {
            let field = line.split(separator: ":", maxSplits: 1)
            if field.count == 2 { fields[field[0].lowercased()] = field[1].trimmingCharacters(in: .whitespaces) }
        }
        guard fields["authorization"] == "Bearer " + token else {
            throw HTTPFailure(status: 401, message: "无法验证 Codex 引擎的本机连接。")
        }
        guard let length = Int(fields["content-length"] ?? ""), (1...48 * 1024 * 1024).contains(length) else {
            throw HTTPFailure(status: 413, message: "Invalid provider request size.")
        }
        buffer.removeSubrange(..<end.upperBound)
        while buffer.count < length { buffer.append(try await receive(from: connection)) }
        return Data(buffer.prefix(length))
    }

    private func receive(from connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, _, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: CancellationError())
                }
            }
        }
    }

    private func send(_ data: Data, to connection: NWConnection) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(
                content: data,
                completion: .contentProcessed { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                })
        }
    }

    private func errorDetail(from bytes: URLSession.AsyncBytes) async throws -> String {
        var data = Data()
        for try await byte in bytes {
            if data.count >= 16 * 1024 { return "" }
            data.append(byte)
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? RPCObject,
            let error = object["error"] as? RPCObject, let detail = error["message"] as? String
        else { return "" }
        return String(safe(detail).prefix(600))
    }

    private func safe(_ message: String) -> String {
        redact(message.replacingOccurrences(of: key, with: "[API Key]").replacingOccurrences(of: token, with: "[本机凭据]"))
    }

    private func sendError(_ message: String, status: Int, to connection: NWConnection) async throws {
        let body = try JSONSerialization.data(withJSONObject: [
            "error": ["message": safe(message), "type": "provider_error"]
        ])
        let http = (400...599).contains(status) ? status : 502
        var data = Data(
            "HTTP/1.1 \(http) Request Failed\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                .utf8)
        data.append(body)
        try await send(data, to: connection)
    }
}

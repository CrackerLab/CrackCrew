import Foundation
import Network
import Synchronization
import Testing
@testable import GlassCrewCore

private final class ChatCompletionFixture: Sendable {
    struct Request: Sendable {
        var headers: [String: String]
        var body: Data
    }

    struct Response: Sendable {
        var status = 200
        var type = "application/json"
        var body: String
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "CrackCrew.ChatCompletionFixture")
    private let responses: [Response]
    private let recorded = Mutex<[Request]>([])

    init(_ responses: [Response]) throws {
        self.responses = responses
        let parameters = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    var requests: [Request] { recorded.withLock { $0 } }

    func start() async throws -> URL {
        let ports = AsyncThrowingStream<UInt16, any Error> { continuation in
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if let port = self?.listener.port { continuation.yield(port.rawValue) }
                    continuation.finish()
                case .failed(let error): continuation.finish(throwing: error)
                case .cancelled: continuation.finish()
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { connection.cancel(); return }
                connection.start(queue: queue)
                receive(connection, buffered: Data())
            }
            listener.start(queue: queue)
        }
        var iterator = ports.makeAsyncIterator()
        let port = try #require(try await iterator.next())
        return try #require(URL(string: "http://127.0.0.1:\(port)/v1"))
    }

    func stop() { listener.cancel() }

    private func receive(_ connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            guard let self, error == nil else { connection.cancel(); return }
            var buffer = buffered
            if let data { buffer.append(data) }
            if let split = buffer.range(of: Data("\r\n\r\n".utf8)),
               let head = String(data: buffer[..<split.lowerBound], encoding: .utf8) {
                var headers: [String: String] = [:]
                for line in head.components(separatedBy: "\r\n").dropFirst() {
                    let pair = line.split(separator: ":", maxSplits: 1)
                    if pair.count == 2 {
                        headers[pair[0].lowercased()] = pair[1].trimmingCharacters(in: .whitespaces)
                    }
                }
                let length = Int(headers["content-length"] ?? "0") ?? 0
                if buffer.count - split.upperBound >= length {
                    let body = Data(buffer[split.upperBound..<(split.upperBound + length)])
                    respond(to: connection, request: Request(headers: headers, body: body))
                    return
                }
            }
            if complete || buffer.count > 65_536 {
                connection.cancel()
            } else {
                receive(connection, buffered: buffer)
            }
        }
    }

    private func respond(to connection: NWConnection, request: Request) {
        let index = recorded.withLock { requests in
            requests.append(request)
            return requests.count - 1
        }
        let response = responses.indices.contains(index) ? responses[index] : Response(status: 500, body: "{}")
        let head = """
        HTTP/1.1 \(response.status) Fixture\r
        Content-Type: \(response.type)\r
        Content-Length: \(response.body.utf8.count)\r
        Connection: close\r
        \r

        """
        connection.send(content: Data((head + response.body).utf8), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

struct OpenAICompatibilityChecks {
    @Test(arguments: [400, 422])
    func retriesWithoutStreamOptionsAndStreamsReply(status: Int) async throws {
        let server = try ChatCompletionFixture([
            .init(status: status, body: #"{"error":{"message":"unknown parameter stream_options"}}"#),
            .init(type: "text/event-stream", body: """
            : heartbeat

            data: {"model":"fixture-v2","choices":[{"delta":{"reasoning_content":"thinking"}}]}

            data: {"choices":[{"delta":{"content":"streamed reply"},"finish_reason":"stop"}]}

            data: {"choices":[],"usage":{"prompt_tokens":3,"completion_tokens":2,"total_tokens":5}}

            data: [DONE]

            """)
        ])
        defer { server.stop() }
        let (result, deltas) = try await run(against: server)
        #expect(result.errorKind == .none)
        #expect(result.finalText == "streamed reply")
        #expect(deltas == ["streamed reply"])
        #expect(result.thinkingText == "thinking")
        #expect(result.usage?.totalTokens == 5)
        #expect(result.resolvedModel == "fixture-v2")
        let requests = server.requests
        try #require(requests.count == 2)
        #expect(requests.allSatisfy {
            $0.headers["accept"] == "text/event-stream" && $0.headers["cache-control"] == "no-cache"
        })
        let first = try #require(try JSONSerialization.jsonObject(with: requests[0].body) as? [String: Any])
        let second = try #require(try JSONSerialization.jsonObject(with: requests[1].body) as? [String: Any])
        #expect((first["stream_options"] as? [String: Bool])?["include_usage"] == true)
        #expect(second["stream_options"] == nil)
        #expect(second["stream"] as? Bool == true)
        #expect(second["model"] as? String == first["model"] as? String)
        #expect(second["messages"] as? [[String: String]] == first["messages"] as? [[String: String]])
    }

    @Test(arguments: [true, false])
    func retriesAtMostOnceAndOnlyForStreamOptions(matchingParameter: Bool) async throws {
        let message = matchingParameter ? "unsupported stream_options" : "invalid model"
        let body = #"{"error":{"message":""# + message + #""}}"#
        let server = try ChatCompletionFixture(Array(repeating: .init(status: 400, body: body), count: 2))
        defer { server.stop() }
        let (result, _) = try await run(against: server)
        #expect(result.errorKind == .generic)
        #expect(result.errorMessage?.contains(message) == true)
        #expect(server.requests.count == (matchingParameter ? 2 : 1))
    }

    @Test(arguments: ["application/json", "text/event-stream"])
    func acceptsPlainJSONCompletion(contentType: String) async throws {
        let server = try ChatCompletionFixture([.init(type: contentType, body: """
        {
          "model": "fixture-json",
          "choices": [{"message": {"content": "JSON reply", "reasoning": "JSON thought"}, "finish_reason": "stop"}],
          "usage": {"prompt_tokens": 2, "completion_tokens": 3}
        }
        """)])
        defer { server.stop() }
        let (result, deltas) = try await run(against: server)
        #expect(result.errorKind == .none)
        #expect(result.finalText == "JSON reply")
        #expect(deltas == ["JSON reply"])
        #expect(result.thinkingText == "JSON thought")
        #expect(result.resolvedModel == "fixture-json")
        #expect(result.usage?.totalTokens == 5)
        #expect(server.requests.count == 1)
    }

    @Test func surfacesPlainJSONErrorFromHTTP200() async throws {
        let server = try ChatCompletionFixture([.init(body: #"{"error":{"message":"fixture provider rejected request"}}"#)])
        defer { server.stop() }
        let (result, deltas) = try await run(against: server)
        #expect(result.errorKind == .generic)
        #expect(result.errorMessage?.contains("fixture provider rejected request") == true)
        #expect(deltas.isEmpty)
        #expect(server.requests.count == 1)
    }

    @Test func retainsPartialOutputWhenStreamEndsBeforeCompletion() async throws {
        let server = try ChatCompletionFixture([.init(type: "text/event-stream", body: """
        data: {"choices":[{"delta":{"content":"partial reply"}}]}


        """)])
        defer { server.stop() }
        let (result, deltas) = try await run(against: server)
        #expect(result.errorKind == .network)
        #expect(result.finalText == "partial reply")
        #expect(deltas == ["partial reply"])
    }

    private func run(against server: ChatCompletionFixture) async throws -> (RunnerResult, [String]) {
        let baseURL = try await server.start()
        var agent = AgentConfig.defaultRoster()[0]
        agent.driver = .openAIAPI
        agent.apiBaseURL = baseURL.absoluteString
        agent.apiKey = "fixture-key"
        agent.modelId = "fixture-model"
        let deltas = Mutex<[String]>([])
        let result = await CLIRunner().run(
            agent: agent, prompt: "fixture prompt", workingDirectory: FileManager.default.temporaryDirectory,
            sessionId: nil, handle: ActiveRunHandle(agentId: agent.id, roomId: UUID()),
            onStreamDelta: { delta in deltas.withLock { $0.append(delta) } }, onActivity: { _ in }
        )
        return (result, deltas.withLock { $0 })
    }
}

import AsyncHTTPClient
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import Testing
import Vapor

@testable import IPWhoVapor

/// A reply captured from GET /ip/91.0.0.1?get=geoLocation,timezone,currency,security
let germany: Data = try! Data(
    contentsOf: Bundle.module.url(forResource: "reply-91.0.0.1", withExtension: "json")!)

func germanyReply() -> IPWhoResponse { IPWhoResponse(status: 200, body: germany) }

func reply(_ status: Int, _ body: String = "{}") -> IPWhoResponse {
    IPWhoResponse(status: status, body: Data(body.utf8))
}

func refusal(_ status: Int, _ code: String) -> IPWhoResponse {
    reply(status, "{\"error\":\"\(code)\"}")
}

/// A stand-in for the API: no key, no network.
final class FakeAPI: IPWhoTransport {
    typealias Answer = @Sendable (Int, String) async throws -> IPWhoResponse

    private let recorded = NIOLockedValueBox<[(url: String, headers: [String: String])]>([])
    private let answer: Answer
    private let closed = NIOLockedValueBox(false)

    var isShutDown: Bool {
        closed.withLockedValue { $0 }
    }

    func shutdown() async throws {
        closed.withLockedValue { $0 = true }
    }

    init(_ answer: @escaping Answer = { _, _ in germanyReply() }) {
        self.answer = answer
    }

    var calls: [(url: String, headers: [String: String])] {
        recorded.withLockedValue { $0 }
    }

    func get(url: String, headers: [String: String]) async throws -> IPWhoResponse {
        let count = recorded.withLockedValue { calls -> Int in
            calls.append((url: url, headers: headers))
            return calls.count
        }
        return try await answer(count, url)
    }
}

/// Collects what reaches the error hook, or counts how often something ran.
final class Box<Value: Sendable>: Sendable {
    private let stored = NIOLockedValueBox<[Value]>([])
    var values: [Value] { stored.withLockedValue { $0 } }
    var count: Int { values.count }
    func add(_ value: Value) { stored.withLockedValue { $0.append(value) } }
}

/// The lookup as the tests use it: one trusted proxy and errors collected.
func addLookup(
    _ app: Application,
    _ api: any IPWhoTransport,
    errors: Box<IPWhoError> = Box(),
    configure: (inout IPWhoConfiguration) -> Void = { _ in }
) throws {
    app.middleware.use(
        try IPWhoMiddleware(app) {
            $0.apiKey = "test-key"
            $0.transport = api
            $0.trustedProxies = 1
            $0.onError = { errors.add($0) }
            configure(&$0)
        })
}

/// Routes that answer with what the lookup found.
func addShowRoutes(_ app: Application) {
    app.get { req -> IPWhoInfo in req.ipwho ?? .unanswered("not_run") }
    app.get(.catchall) { req -> IPWhoInfo in req.ipwho ?? .unanswered("not_run") }
}

struct Reply: Sendable {
    let status: Int
    let headers: HTTPHeaders
    let body: String
}

struct TestServer: Sendable {
    let port: Int
    let client: HTTPClient

    func get(
        _ ip: String? = nil,
        _ path: String = "/",
        method: HTTPMethod = .GET,
        headers: [(String, String)] = []
    ) async throws -> Reply {
        var request = HTTPClientRequest(url: "http://127.0.0.1:\(port)\(path)")
        request.method = method
        if let ip { request.headers.add(name: "X-Forwarded-For", value: ip) }
        for (name, value) in headers { request.headers.add(name: name, value: value) }
        let response = try await client.execute(request, timeout: .seconds(20))
        let body = try await response.body.collect(upTo: 1 << 20)
        return Reply(status: Int(response.status.code), headers: response.headers, body: String(buffer: body))
    }

    func info(_ ip: String? = nil, _ path: String = "/") async throws -> IPWhoInfo {
        let reply = try await get(ip, path)
        try #require(reply.status == 200, "\(path): \(reply.body)")
        return try JSONDecoder().decode(IPWhoInfo.self, from: Data(reply.body.utf8))
    }
}

/// Runs a real Vapor application on a free local port.
func withServer(
    _ configure: (Application) throws -> Void,
    test: (TestServer) async throws -> Void
) async throws {
    let app = try await Application.make(.testing)
    var configuration = HTTPClient.Configuration()
    configuration.redirectConfiguration = .disallow
    let client = HTTPClient(eventLoopGroupProvider: .singleton, configuration: configuration)
    var failure: (any Error)?
    do {
        try configure(app)
        app.http.server.configuration.hostname = "127.0.0.1"
        app.http.server.configuration.port = 0
        try await app.asyncBoot()
        try await app.server.start(address: .hostname("127.0.0.1", port: 0))
        do {
            let port = try #require(app.http.server.shared.localAddress?.port)
            try await test(TestServer(port: port, client: client))
        } catch {
            failure = error
        }
        await app.server.shutdown()
    } catch {
        failure = error
    }
    try await client.shutdown()
    try await app.asyncShutdown()
    if let failure { throw failure }
}

/// Waits for something the error hook does on its own task.
func eventually(_ condition: () -> Bool) async throws {
    for _ in 0..<300 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("it did not happen within 3 seconds")
}

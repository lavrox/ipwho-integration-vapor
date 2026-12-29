import AsyncHTTPClient
import Foundation
import NIOCore

/// A reply from the API.
public struct IPWhoResponse: Sendable {
    public var status: Int
    public var body: Data

    public init(status: Int, body: Data) {
        self.status = status
        self.body = body
    }
}

/// Makes the HTTP call. Replace it in tests.
///
/// It must not follow redirects, so the key is never sent anywhere else, and it must
/// not block its thread. The middleware enforces the time limit itself and cancels the
/// task when it is over.
public protocol IPWhoTransport: Sendable {
    func get(url: String, headers: [String: String]) async throws -> IPWhoResponse
    /// Called once the application has shut down, with either `shutdown()` or
    /// `asyncShutdown()`, and if the middleware could not be set up.
    func shutdown() async throws
}

extension IPWhoTransport {
    public func shutdown() async throws {}
}

/// The default transport: an AsyncHTTPClient of its own, so your application's client
/// and its configuration are not touched.
public struct IPWhoHTTPClientTransport: IPWhoTransport {
    private let owned: OwnedClient

    /// - Parameter configure: change the client's configuration, for example to set a
    ///   proxy. Redirects stay off whatever you set.
    public init(configure: (inout HTTPClient.Configuration) -> Void = { _ in }) {
        var configuration = HTTPClient.Configuration()
        configuration.timeout = .init(connect: .seconds(5), read: .seconds(5))
        configuration.connectionPool.retryConnectionEstablishment = false
        configure(&configuration)
        // AsyncHTTPClient follows redirects unless it is told not to.
        configuration.redirectConfiguration = .disallow
        owned = OwnedClient(HTTPClient(eventLoopGroupProvider: .singleton, configuration: configuration))
    }

    public func get(url: String, headers: [String: String]) async throws -> IPWhoResponse {
        var request = HTTPClientRequest(url: url)
        for (name, value) in headers {
            request.headers.add(name: name, value: value)
        }
        // The caller cancels sooner than this.
        let response = try await owned.client.execute(request, timeout: .hours(1))
        let body = try await response.body.collect(upTo: 1 << 20)
        return IPWhoResponse(status: Int(response.status.code), body: Data(body.readableBytesView))
    }

    public func shutdown() async throws {
        try await owned.client.shutdown()
    }
}

/// An HTTPClient released without being shut down stops the program in debug builds,
/// so this one is shut down when the last copy of the transport goes.
private final class OwnedClient: Sendable {
    let client: HTTPClient

    init(_ client: HTTPClient) {
        self.client = client
    }

    deinit {
        // Does nothing but report an error to the closure if it is already shut down.
        client.shutdown { _ in }
    }
}

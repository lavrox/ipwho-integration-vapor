import NIOConcurrencyHelpers
import Vapor

/// Settings for ``IPWhoMiddleware``.
public struct IPWhoConfiguration: Sendable {
    /// Sent in the `X-API-Key` header, never in the URL.
    public var apiKey: String? = Environment.get("IPWHO_API_KEY")
    /// Longest a request waits for a lookup.
    public var timeout: Duration = .milliseconds(1500)
    /// How long an answer is kept.
    public var cacheTTL: Duration = .seconds(24 * 60 * 60)
    /// Most addresses kept in memory.
    public var maxEntries = 10_000
    /// How many proxies you control stand in front of the app. The visitor's address
    /// is then taken that many places from the right of `X-Forwarded-For`.
    public var trustedProxies = 0
    /// Where the visitor's address comes from, instead of the two settings above.
    public var getIP: (@Sendable (Request) async throws -> String?)? = nil
    /// Return true to make no lookup. Country rules then treat the country as unknown.
    public var skip: (@Sendable (Request) async throws -> Bool)? = nil
    /// Receives failed lookups and warnings. The default logs a warning.
    public var onError: (@Sendable (IPWhoError) async throws -> Void)? = nil
    /// What makes the HTTP call. ``IPWhoHTTPClientTransport`` when nil.
    public var transport: (any IPWhoTransport)? = nil

    public init() {}
}

private struct IPWhoInfoKey: StorageKey {
    typealias Value = IPWhoInfo
}

extension Request {
    /// What ``IPWhoMiddleware`` found for this request, or nil if it has not run.
    public var ipwho: IPWhoInfo? {
        storage[IPWhoInfoKey.self]
    }
}

/// Looks up the visitor's IP address and sets `request.ipwho`. It never fails the
/// request: if there is no answer, the values are nil and `error` says why.
public struct IPWhoMiddleware: AsyncMiddleware {
    private let client: IPWhoClient
    private let trustedProxies: Int
    private let getIP: (@Sendable (Request) async throws -> String?)?
    private let skip: (@Sendable (Request) async throws -> Bool)?
    private let warnedNoPublicIP = NIOLockedValueBox(false)

    /// - Throws: ``IPWhoConfigurationError`` when the key is missing or a setting is out of range.
    public init(_ application: Application, configure: (inout IPWhoConfiguration) -> Void = { _ in }) throws {
        var configuration = IPWhoConfiguration()
        configure(&configuration)
        // Held from here, so it is shut down even if a setting below is refused.
        let given = configuration.transport.map { ClosedOnRelease($0) }

        let key = configuration.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if key.isEmpty {
            throw IPWhoConfigurationError(
                description: "ipwho: set IPWHO_API_KEY or apiKey. Free key: https://www.ipwho.org/free-plan")
        }
        // Checked here, so no later error has to quote it.
        if !key.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) {
            throw IPWhoConfigurationError(
                description: "ipwho: the API key has a space, a line break or another character that can't be sent")
        }
        if configuration.timeout < .milliseconds(1) || configuration.timeout > .seconds(3600) {
            throw IPWhoConfigurationError(description: "ipwho: timeout must be from 1 ms to 1 hour")
        }
        if configuration.cacheTTL < .zero || configuration.cacheTTL > .seconds(3650 * 24 * 60 * 60) {
            throw IPWhoConfigurationError(description: "ipwho: cacheTTL must be from 0 to 10 years")
        }
        if configuration.maxEntries < 1 {
            throw IPWhoConfigurationError(description: "ipwho: maxEntries must be at least 1")
        }
        if configuration.trustedProxies < 0 {
            throw IPWhoConfigurationError(description: "ipwho: trustedProxies must be 0 or more")
        }

        let transport = given ?? ClosedOnRelease(IPWhoHTTPClientTransport())
        let logger = application.logger
        let onError: @Sendable (IPWhoError) async throws -> Void
        if let hook = configuration.onError {
            onError = hook
        } else {
            onError = { error in logger.warning("\(error.message)") }
        }
        client = IPWhoClient(
            key: key, timeout: configuration.timeout, cacheTTL: configuration.cacheTTL,
            maxEntries: configuration.maxEntries, transport: transport, onError: onError)
        trustedProxies = configuration.trustedProxies
        getIP = configuration.getIP
        skip = configuration.skip
    }

    public func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        request.storage[IPWhoInfoKey.self] = try await resolve(request)
        return try await next.respond(to: request)
    }

    private func resolve(_ request: Request) async throws -> IPWhoInfo {
        if let skip, try await skip(request) { return .unanswered("skipped") }
        let value: String?
        if let getIP {
            value = try await getIP(request)
        } else {
            value = address(of: request)
        }
        guard let ip = PublicIP(value) else {
            // A forwarded request with no public address usually means a proxy setting
            // is wrong, and then no visitor's country is ever known.
            if !request.headers["X-Forwarded-For"].isEmpty { warnNoPublicIP() }
            return .unanswered("no_public_ip")
        }
        return await client.lookup(ip)
    }

    /// The connection's address, or with trusted proxies the entry that many places
    /// from the right of all the `X-Forwarded-For` lines. A forwarded header is never
    /// read otherwise. (Vapor's `peerAddress` does read them, so it is not used.)
    private func address(of request: Request) -> String? {
        let lines = request.headers["X-Forwarded-For"]
        if trustedProxies == 0 || lines.isEmpty { return request.remoteAddress?.ipAddress }
        let entries = lines.flatMap { $0.split(separator: ",", omittingEmptySubsequences: false) }
        // Fewer entries than proxies: the request did not come the expected way.
        if entries.count < trustedProxies { return nil }
        return String(entries[entries.count - trustedProxies])
    }

    private func warnNoPublicIP() {
        let first = warnedNoPublicIP.withLockedValue { warned -> Bool in
            if warned { return false }
            warned = true
            return true
        }
        if first {
            client.report(
                IPWhoError(
                    code: "no_public_ip", status: nil,
                    message: "ipwho: no public address for a forwarded request. Check trustedProxies or getIP."))
        }
    }
}

/// Shuts the transport down once nothing holds the middleware any more. A lifecycle
/// handler would be too early: Vapor runs those while the server is still answering,
/// and new visitors would get no country.
private final class ClosedOnRelease: IPWhoTransport {
    private let transport: any IPWhoTransport

    init(_ transport: any IPWhoTransport) {
        self.transport = transport
    }

    func get(url: String, headers: [String: String]) async throws -> IPWhoResponse {
        try await transport.get(url: url, headers: headers)
    }

    deinit {
        let transport = self.transport
        Task.detached {
            try? await transport.shutdown()
        }
    }
}

import Vapor

/// Block or allow countries for a route group, or for the whole application.
/// ``IPWhoMiddleware`` must run before it.
///
/// ```swift
/// let shop = app.grouped(try IPWhoCountryRule(block: ["AQ"]))
/// ```
public struct IPWhoCountryRule: AsyncMiddleware {
    private let blocked: Set<String>
    private let allowed: Set<String>?
    private let blockUnknown: Bool
    private let status: HTTPResponseStatus
    private let onBlock: (@Sendable (Request) async throws -> Response)?

    /// Refuses visitors from the listed countries (two-letter codes).
    public init(
        block countries: [String],
        blockUnknown: Bool = false,
        status: HTTPResponseStatus = .forbidden,
        onBlock: (@Sendable (Request) async throws -> Response)? = nil
    ) throws {
        try self.init(
            blocked: Self.codes(countries, "block"), allowed: nil, blockUnknown: blockUnknown, status: status,
            onBlock: onBlock)
    }

    /// Lets through only visitors from the listed countries (see `blockUnknown`).
    public init(
        allow countries: [String],
        blockUnknown: Bool = false,
        status: HTTPResponseStatus = .forbidden,
        onBlock: (@Sendable (Request) async throws -> Response)? = nil
    ) throws {
        let allowed = try Self.codes(countries, "allow")
        if allowed.isEmpty {
            throw IPWhoConfigurationError(description: "allow: the list is empty, which would block every country")
        }
        try self.init(
            blocked: [], allowed: allowed, blockUnknown: blockUnknown, status: status, onBlock: onBlock)
    }

    private init(
        blocked: Set<String>,
        allowed: Set<String>?,
        blockUnknown: Bool,
        status: HTTPResponseStatus,
        onBlock: (@Sendable (Request) async throws -> Response)?
    ) throws {
        if !(400...599).contains(Int(status.code)) {
            throw IPWhoConfigurationError(description: "country rule: status must be from 400 to 599")
        }
        self.blocked = blocked
        self.allowed = allowed
        self.blockUnknown = blockUnknown
        self.status = status
        self.onBlock = onBlock
    }

    private static func codes(_ countries: [String], _ name: String) throws -> Set<String> {
        var codes: Set<String> = []
        for value in countries {
            let code = value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            if code.isEmpty { continue }
            if code == "UK" {
                throw IPWhoConfigurationError(description: "\(name): use \"GB\" for the United Kingdom")
            }
            if code == "EU" {
                throw IPWhoConfigurationError(
                    description: "\(name): \"EU\" is not a country. List each one, or check request.ipwho?.isEU")
            }
            if code.utf8.count != 2 || !code.utf8.allSatisfy({ $0 >= 65 && $0 <= 90 }) {
                throw IPWhoConfigurationError(description: "\(name): \"\(value)\" is not a two-letter country code")
            }
            codes.insert(code)
        }
        return codes
    }

    private func refuses(_ countryCode: String?) -> Bool {
        guard let code = countryCode?.uppercased() else { return blockUnknown }
        if blocked.contains(code) { return true }
        if let allowed { return !allowed.contains(code) }
        return false
    }

    public func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        guard let info = request.ipwho else {
            // Never a silent pass.
            throw IPWhoConfigurationError(description: "ipwho: add IPWhoMiddleware before the country rule")
        }
        if !refuses(info.countryCode) {
            return try await next.respond(to: request)
        }
        let response: Response
        if let onBlock {
            response = try await onBlock(request)
        } else {
            response = Response(
                status: status,
                headers: ["content-type": "text/plain; charset=utf-8"],
                body: .init(string: "Sorry, this is not available in your country."))
        }
        response.headers.replaceOrAdd(name: "Cache-Control", value: "private, no-store")
        return response
    }
}

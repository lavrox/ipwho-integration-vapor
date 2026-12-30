// One real lookup through the middleware, with its own transport and API address.
import Foundation
import IPWhoVapor
import Vapor

private struct Done: AsyncResponder {
    func respond(to request: Request) async throws -> Response {
        Response(status: .ok)
    }
}

@main
struct Live {
    static func main() async {
        do {
            exit(try await check())
        } catch {
            print("LIVE FAIL error=\(type(of: error))")
            exit(1)
        }
    }

    static func check() async throws -> Int32 {
        if (Environment.get("IPWHO_API_KEY") ?? "").isEmpty {
            print("LIVE FAIL error=missing_key")
            return 1
        }
        let app = try await Application.make(.testing)
        let middleware = try IPWhoMiddleware(app) {
            $0.getIP = { _ in "91.0.0.1" }
            $0.timeout = .seconds(15)
            $0.onError = { _ in }
        }
        let request = Request(application: app, on: app.eventLoopGroup.next())
        _ = try await middleware.respond(to: request, chainingTo: Done())
        let found = request.ipwho
        try await app.asyncShutdown()

        guard let info = found, info.error == nil,
            let country = info.countryCode, country.count == 2,
            let currency = info.currency, !currency.isEmpty,
            let timezone = info.timezone, !timezone.isEmpty
        else {
            print("LIVE FAIL error=\(found?.error ?? "missing_field")")
            return 1
        }
        print("LIVE OK country=\(country) currency=\(currency) timezone=\(timezone)")
        return 0
    }
}

// From the repository root:
//   IPWHO_API_KEY=your-key TRUSTED_PROXIES=1 swift run --package-path example
//   curl -H 'X-Forwarded-For: 91.0.0.1' http://localhost:8080/
// TRUSTED_PROXIES=1 lets the header above stand in for a visitor's address while
// you test. In production, set it to the number of proxies you really have.
import IPWhoVapor
import Vapor

@main
struct Example {
    static func main() async throws {
        let environment = try Environment.detect()
        let app = try await Application.make(environment)
        do {
            try configure(app)
            try await app.execute()
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    static func configure(_ app: Application) throws {
        app.middleware.use(
            try IPWhoMiddleware(app) {
                $0.trustedProxies = Environment.get("TRUSTED_PROXIES").flatMap { Int($0) } ?? 0
                $0.skip = { $0.url.path == "/favicon.ico" }
            })

        app.get { req -> String in
            let visitor = req.ipwho
            return "country=\(visitor?.countryCode ?? "-") currency=\(visitor?.currency ?? "-") "
                + "timezone=\(visitor?.timezone ?? "-") error=\(visitor?.error ?? "-")\n"
        }

        // Refused for the listed countries.
        let blocked = (Environment.get("BLOCKED_COUNTRIES") ?? "AQ").components(separatedBy: ",")
        let shop = app.grouped(try IPWhoCountryRule(block: blocked))
        shop.get("shop") { req -> String in
            "Shop open. Prices in \(req.ipwho?.currency ?? "USD").\n"
        }

        // Only for Australia and New Zealand, and refused when the country is unknown.
        let anz = app.grouped(try IPWhoCountryRule(allow: ["AU", "NZ"], blockUnknown: true))
        anz.get("anz") { _ -> String in
            "Kia ora, and g’day.\n"
        }
    }
}

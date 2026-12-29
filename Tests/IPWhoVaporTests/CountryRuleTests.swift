import Foundation
import NIOCore
import NIOHTTP1
import Testing
import Vapor

@testable import IPWhoVapor

private let de = "91.0.0.1"
private let unknown = "10.0.0.1"

/// A guarded handler that counts how often it runs.
private func page(_ routes: any RoutesBuilder, _ path: String = "", runs: Box<String> = Box()) {
    routes.get(path.pathComponents) { _ -> String in
        runs.add("run")
        return "the page"
    }
}

private func guarded(_ rule: IPWhoCountryRule, api: FakeAPI = FakeAPI()) -> (Application) throws -> Void {
    { app in
        try addLookup(app, api)
        page(app.grouped(rule), "guarded")
        page(app, "open")
    }
}

@Suite(.serialized)
struct CountryRuleTests {
    @Test func blockRefusesAListedCountry() async throws {
        try await withServer(guarded(try IPWhoCountryRule(block: ["de"]))) { server in
            let refused = try await server.get(de, "/guarded")
            #expect(refused.status == 403)
            #expect(refused.headers.first(name: "cache-control") == "private, no-store")
            #expect(refused.body == "Sorry, this is not available in your country.")
            #expect(try await server.get(de, "/open").status == 200)
        }
        try await withServer(guarded(try IPWhoCountryRule(block: ["FR"]))) { server in
            #expect(try await server.get(de, "/guarded").status == 200)
        }
        try await withServer(
            guarded(try IPWhoCountryRule(block: ["DE"], status: .unavailableForLegalReasons))
        ) { server in
            #expect(try await server.get(de, "/guarded").status == 451)
        }
    }

    @Test func allowLetsThroughOnlyTheListedCountries() async throws {
        try await withServer(guarded(try IPWhoCountryRule(allow: ["DE", "FR"]))) { server in
            #expect(try await server.get(de, "/guarded").status == 200)
        }
        try await withServer(guarded(try IPWhoCountryRule(allow: ["AU"]))) { server in
            #expect(try await server.get(de, "/guarded").status == 403)
        }
    }

    @Test func anUnknownCountryIsLetThroughUnlessBlockUnknown() async throws {
        let down = FakeAPI { _, _ in reply(500) }
        for rule in try [IPWhoCountryRule(allow: ["AU"]), IPWhoCountryRule(block: ["DE"])] {
            try await withServer(guarded(rule, api: down)) { server in
                #expect(try await server.get(de, "/guarded").status == 200)
            }
        }
        try await withServer(guarded(try IPWhoCountryRule(block: ["DE"], blockUnknown: true), api: down)) { server in
            #expect(try await server.get(de, "/guarded").status == 403)
            #expect(try await server.get(nil, "/guarded").status == 403)
        }
    }

    @Test func onBlockAnswersItsOwnWayAndThePageDoesNotRun() async throws {
        struct ViewMissing: Error {}
        let runs = Box<String>()
        try await withServer({ app in
            try addLookup(app, FakeAPI())
            let redirect = try IPWhoCountryRule(block: ["DE"], onBlock: { $0.redirect(to: "/sorry") })
            let broken = try IPWhoCountryRule(block: ["DE"], onBlock: { _ in throw ViewMissing() })
            page(app.grouped(redirect), "redirect", runs: runs)
            page(app.grouped(broken), "broken", runs: runs)
        }) { server in
            let redirected = try await server.get(de, "/redirect")
            #expect(redirected.status == 303)
            #expect(redirected.headers.first(name: "location") == "/sorry")
            #expect(redirected.headers.first(name: "cache-control") == "private, no-store")
            #expect(try await server.get(de, "/broken").status == 500)
            #expect(runs.count == 0)
        }
    }

    @Test func rulesOnNestedGroupsAddUp() async throws {
        let runs = Box<String>()
        try await withServer({ app in
            try addLookup(app, FakeAPI())
            let shop = app.grouped("shop").grouped(try IPWhoCountryRule(block: ["DE"]))
            page(shop, runs: runs)
            // Would let Germany in if it replaced the outer rule.
            let books = shop.grouped("books").grouped(try IPWhoCountryRule(block: ["FR"]))
            page(books, runs: runs)
            page(books, ":id", runs: runs)
        }) { server in
            for path in ["/shop", "/shop/books", "/shop/books/1"] {
                #expect(try await server.get(de, path).status == 403, "\(path)")
            }
            #expect(runs.count == 0)
        }
    }

    @Test func rulesHoldForEverySpellingVaporRoutesToTheSameHandler() async throws {
        let runs = Box<String>()
        try await withServer({ app in
            app.routes.caseInsensitive = true
            try addLookup(app, FakeAPI())
            let shop = app.grouped("shop").grouped(try IPWhoCountryRule(block: ["DE"]))
            page(shop, runs: runs)
            page(shop, "cart", runs: runs)
        }) { server in
            let spellings = ["/shop", "/shop/", "//shop", "/SHOP", "/shop?x=1", "/shop/cart", "/shop//cart", "/Shop/Cart"]
            for path in spellings {
                #expect(try await server.get(de, path).status == 403, "\(path)")
                #expect(try await server.get(unknown, path).status == 200, "\(path) reaches the page")
            }
            let before = runs.count
            #expect(try await server.get(de, "/shop", method: .HEAD).status == 403)
            // Whatever Vapor makes of percent-encoding, it never gives the page away.
            for path in ["/%73hop", "/shop/c%61rt", "/shop%2Fcart"] {
                #expect(try await server.get(de, path).status != 200, "\(path)")
            }
            #expect(runs.count == before)
        }
    }

    @Test func aRuleWithoutTheLookupIsAnErrorNotASilentPass() async throws {
        let runs = Box<String>()
        let rule = try IPWhoCountryRule(block: ["DE"])
        try await withServer({ app in
            page(app.grouped(rule), "shop", runs: runs)
        }) { server in
            #expect(try await server.get(de, "/shop").status == 500)
        }
        // Added to the application before the lookup.
        try await withServer({ app in
            app.middleware.use(rule)
            try addLookup(app, FakeAPI())
            page(app, "shop", runs: runs)
        }) { server in
            #expect(try await server.get(de, "/shop").status == 500)
        }
        #expect(runs.count == 0)
    }

    @Test func anApplicationWideRuleCoversUnmatchedPathsToo() async throws {
        try await withServer({ app in
            try addLookup(app, FakeAPI())
            app.middleware.use(try IPWhoCountryRule(block: ["DE"]))
            page(app)
        }) { server in
            #expect(try await server.get(de, "/").status == 403)
            #expect(try await server.get(de, "/nothing-here").status == 403)
            #expect(try await server.get(unknown, "/").status == 200)
        }
    }

    @Test func middlewareGroupedBeforeTheRuleAnswersFirst() async throws {
        // Stands in for an authenticator that refuses or redirects.
        struct Login: AsyncMiddleware {
            func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
                Response(status: .unauthorized)
            }
        }
        try await withServer({ app in
            try addLookup(app, FakeAPI())
            let rule = try IPWhoCountryRule(block: ["DE"])
            page(app.grouped(rule).grouped(Login()), "rule-first")
            page(app.grouped(Login()).grouped(rule), "login-first")
        }) { server in
            #expect(try await server.get(de, "/rule-first").status == 403)
            #expect(try await server.get(de, "/login-first").status == 401)
        }
    }

    @Test func staticFilesNeedAnApplicationWideRuleAheadOfFileMiddleware() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("shop"), withIntermediateDirectories: true)
        try Data("hello\n".utf8).write(to: directory.appendingPathComponent("shop/hello.txt"))
        defer { try? FileManager.default.removeItem(at: directory) }
        let rule = try IPWhoCountryRule(block: ["DE"])

        // A group's rule does not cover files that FileMiddleware serves.
        try await withServer({ app in
            try addLookup(app, FakeAPI())
            app.middleware.use(FileMiddleware(publicDirectory: directory.path + "/"))
            page(app.grouped("shop").grouped(rule))
        }) { server in
            #expect(try await server.get(de, "/shop").status == 403)
            #expect(try await server.get(de, "/shop/hello.txt").body == "hello\n")
        }
        try await withServer({ app in
            try addLookup(app, FakeAPI())
            app.middleware.use(rule)
            app.middleware.use(FileMiddleware(publicDirectory: directory.path + "/"))
        }) { server in
            #expect(try await server.get(de, "/shop/hello.txt").status == 403)
            #expect(try await server.get(unknown, "/shop/hello.txt").body == "hello\n")
        }
    }

    @Test func aRefusedWebSocketGetsTheRefusalBeforeTheUpgrade() async throws {
        let runs = Box<String>()
        try await withServer({ app in
            try addLookup(app, FakeAPI())
            app.grouped(try IPWhoCountryRule(block: ["DE"])).webSocket("live") { _, ws in
                runs.add("run")
                ws.close(promise: nil)
            }
        }) { server in
            let url = "ws://127.0.0.1:\(server.port)/live"
            do {
                let refused: EventLoopFuture<Void> = WebSocket.connect(
                    to: url, headers: ["X-Forwarded-For": de], on: MultiThreadedEventLoopGroup.singleton
                ) { _ in }
                try await refused.get()
                Issue.record("the refused WebSocket was upgraded")
            } catch WebSocketClient.Error.invalidResponseStatus(let head) {
                #expect(head.status == .forbidden)
            }
            #expect(runs.count == 0)

            let allowed: EventLoopFuture<Void> = WebSocket.connect(
                to: url, headers: ["X-Forwarded-For": unknown], on: MultiThreadedEventLoopGroup.singleton
            ) { _ in }
            try await allowed.get()
            try await eventually { runs.count == 1 }
        }
    }

    @Test(arguments: [["Germany"], ["uk"], ["EU"], ["D1"]])
    func aBadCountryCodeIsCaughtAtStart(codes: [String]) {
        #expect(throws: IPWhoConfigurationError.self) { try IPWhoCountryRule(block: codes) }
        #expect(throws: IPWhoConfigurationError.self) { try IPWhoCountryRule(allow: codes) }
    }

    @Test func otherRuleMistakesAreCaughtAtStart() throws {
        #expect(throws: IPWhoConfigurationError.self) { try IPWhoCountryRule(allow: []) }
        #expect(throws: IPWhoConfigurationError.self) { try IPWhoCountryRule(allow: ["", " "]) }
        #expect(throws: IPWhoConfigurationError.self) { try IPWhoCountryRule(block: ["DE"], status: .ok) }
        _ = try IPWhoCountryRule(block: [""])
    }
}

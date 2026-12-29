import AsyncHTTPClient
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import Testing
import Vapor
import VaporTesting

@testable import IPWhoVapor

private func shows(
    _ api: FakeAPI,
    errors: Box<IPWhoError> = Box(),
    configure: @escaping (inout IPWhoConfiguration) -> Void = { _ in }
) -> (Application) throws -> Void {
    { app in
        try addLookup(app, api, errors: errors, configure: configure)
        addShowRoutes(app)
    }
}

/// Lets a transport wait, ignoring cancellation, until the test says.
private actor Gate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        for continuation in waiting { continuation.resume() }
        waiting = []
    }
}

@Suite(.serialized)
struct LookupTests {
    @Test func setsCountryCurrencyTimeZoneAndFlags() async throws {
        try await withServer(shows(FakeAPI())) { server in
            let info = try await server.info("91.0.0.1")
            #expect(info.ip == "91.0.0.1")
            #expect(info.countryCode == "DE")
            #expect(info.country == "Germany")
            #expect(info.isEU == true)
            #expect(info.currency == "EUR")
            #expect(info.timezone == "Europe/Berlin")
            #expect(info.isVpn == false)
            #expect(info.isTor == false)
            #expect(info.error == nil)
            #expect(info.data?["geoLocation"]?["postal_Code"]?.string == "40211")  // the API's own key names
            #expect(info.data?["timezone"]?["time_zone"]?.string == "Europe/Berlin")
            #expect(info.data?["timezone"]?["current_time"] == nil)
        }
    }

    @Test func noKnownCountryGivesNilsNotInTheEU() async throws {
        // The shape returned for 2606:4700:4700::1111 on 29 December 2026.
        let api = FakeAPI { _, _ in
            reply(200, #"{"success":true,"data":{"currency":null,"geoLocation":{"countryCode":null,"country":null,"is_in_eu":true}}}"#)
        }
        try await withServer(shows(api)) { server in
            let info = try await server.info("2606:4700:4700::1111")
            #expect(info.countryCode == nil)
            #expect(info.isEU == nil)
            #expect(info.currency == nil)
            #expect(info.timezone == nil)
            #expect(info.isVpn == nil)
            #expect(info.error == nil)
        }
    }

    @Test func sendsTheKeyInAHeaderOnly() async throws {
        let api = FakeAPI()
        try await withServer(shows(api)) { server in
            _ = try await server.info("91.0.0.1")
        }
        let call = try #require(api.calls.first)
        #expect(call.url == "https://api.ipwho.org/ip/91.0.0.1?get=geoLocation,timezone,currency,security")
        #expect(call.headers["X-API-Key"] == "test-key")
        #expect(call.headers["User-Agent"] == "ipwho-vapor/0.1.0")
    }

    @Test func oneLookupForRepeatAndSimultaneousRequests() async throws {
        let api = FakeAPI { _, _ in
            try await Task.sleep(for: .milliseconds(100))
            return germanyReply()
        }
        try await withServer(shows(api)) { server in
            async let first = server.info("91.0.0.1")
            async let second = server.info("91.0.0.1")
            async let third = server.info("91.0.0.1")
            let all = try await [first, second, third]
            #expect(all.allSatisfy { $0.countryCode == "DE" })
            _ = try await server.info("91.0.0.1")
            #expect(api.calls.count == 1)
        }
    }

    @Test func looksAnAddressUpAgainWhenTheCacheTimeIsOver() async throws {
        let api = FakeAPI()
        try await withServer(shows(api) { $0.cacheTTL = .zero }) { server in
            _ = try await server.info("91.0.0.1")
            _ = try await server.info("91.0.0.1")
            #expect(api.calls.count == 2)
        }
    }

    @Test func keepsAtMostMaxEntries() async throws {
        let api = FakeAPI()
        try await withServer(shows(api) { $0.maxEntries = 1 }) { server in
            _ = try await server.info("91.0.0.1")
            _ = try await server.info("91.0.0.2")
            _ = try await server.info("91.0.0.1")
            #expect(api.calls.count == 3)
        }
    }

    @Test func privateAndReservedAddressesAreNotSent() async throws {
        let api = FakeAPI()
        try await withServer(shows(api)) { server in
            let addresses: [String?] = [
                nil, "10.0.0.1", "192.168.1.5", "172.31.0.1", "100.64.0.1", "::1", "::", "fd00::1", "fe80::1%eth0",
                "::ffff:127.0.0.1", "garbage", "1.2.3", "91.0.0.999", "192.0.2.1", "198.51.100.7", "203.0.113.9",
                "2001:db8::1", "64:ff9b::5b00:1", "224.0.0.1", "255.255.255.255", "1:2:3:4:5:6:7:8:9", ":::",
            ]
            for ip in addresses {
                let info = try await server.info(ip)
                #expect(info.error == "no_public_ip", "\(ip ?? "none")")
            }
            #expect(api.calls.isEmpty)
        }
    }

    @Test func cleansPortsAndReadsIPv4WrittenAsIPv6() async throws {
        let api = FakeAPI()
        try await withServer(shows(api)) { server in
            let cases = [
                ("91.0.0.1:5555", "91.0.0.1"),
                ("[2a02:8100::1]:443", "2a02:8100::1"),
                ("::ffff:5b00:2", "91.0.0.2"),
                ("::FFFF:5B00:0003", "91.0.0.3"),
                ("0:0:0:0:0:ffff:5b00:4", "91.0.0.4"),
                ("0000:0000:0000:0000:0000:ffff:91.0.0.5", "91.0.0.5"),
                ("[::ffff:91.0.0.6]:443", "91.0.0.6"),
            ]
            for (sent, ip) in cases {
                let answer1 = try await server.info(sent)
                #expect(answer1.ip == ip, "\(sent)")
            }
            #expect(api.calls.count == cases.count)  // one each: they are different visitors
            let answer2 = try await server.info("::ffff:a00:1")  // 10.0.0.1
            #expect(answer2.error == "no_public_ip")
        }
    }

    @Test func ipv6AddressesInOneSlash64ShareALookup() async throws {
        let api = FakeAPI()
        try await withServer(shows(api)) { server in
            let answer3 = try await server.info("2a02:8100:1:2::1")
            #expect(answer3.ip == "2a02:8100:1:2::1")
            let second = try await server.info("2a02:8100:0001:0002:ffff:ffff:ffff:ffff")
            #expect(second.ip == "2a02:8100:0001:0002:ffff:ffff:ffff:ffff")
            #expect(second.countryCode == "DE")
            #expect(api.calls.count == 1)
            _ = try await server.info("2a02:8100:1:3::1")
            _ = try await server.info("2a02:8100::1")
            #expect(api.calls.count == 3)
        }
    }

    @Test func forwardedHeadersAreNotBelievedByDefault() async throws {
        let api = FakeAPI()
        try await withServer(shows(api) { $0.trustedProxies = 0 }) { server in
            let reply = try await server.get(
                "91.0.0.1", headers: [("Forwarded", "for=91.0.0.2"), ("X-Real-IP", "91.0.0.3")])
            #expect(reply.body.contains("no_public_ip"))
            #expect(api.calls.isEmpty)
        }
    }

    @Test func countsTrustedProxiesFromTheRightOfEveryLine() async throws {
        let api = FakeAPI()
        try await withServer(shows(api)) { server in
            let answer4 = try await server.info("8.8.4.4, 91.0.0.1")
            #expect(answer4.ip == "91.0.0.1")
            // A second header line, as some proxies add: the last line counts.
            let twoLines = try await server.get("8.8.4.4", headers: [("X-Forwarded-For", "91.0.0.2")])
            #expect(twoLines.body.contains("91.0.0.2"))
            #expect(!twoLines.body.contains("8.8.4.4"))
        }
        try await withServer(shows(api) { $0.trustedProxies = 2 }) { server in
            let answer5 = try await server.info("8.8.4.4, 91.0.0.3, 10.0.0.1")
            #expect(answer5.ip == "91.0.0.3")
            let twoLines = try await server.get("8.8.4.4, 91.0.0.4", headers: [("X-Forwarded-For", "10.0.0.1")])
            #expect(twoLines.body.contains("91.0.0.4"))
            // Fewer entries than proxies: nothing the visitor wrote is used.
            let answer6 = try await server.info("91.0.0.5")
            #expect(answer6.error == "no_public_ip")
        }
    }

    @Test func skipMakesNoLookup() async throws {
        let api = FakeAPI()
        try await withServer({ app in
            try addLookup(app, api) { $0.skip = { $0.route?.path.string == "health" } }
            app.get("health") { req -> IPWhoInfo in req.ipwho ?? .unanswered("not_run") }
        }) { server in
            let answer7 = try await server.info("91.0.0.1", "/health")
            #expect(answer7.error == "skipped")
            #expect(api.calls.isEmpty)
        }
    }

    @Test func getIPChoosesTheAddress() async throws {
        try await withServer(shows(FakeAPI()) { $0.getIP = { $0.headers.first(name: "x-real") } }) { server in
            let chosen = try await server.get("91.0.0.1", headers: [("x-real", "91.0.0.9")])
            #expect(chosen.body.contains("91.0.0.9"))
            let answer8 = try await server.info("91.0.0.1")
            #expect(answer8.error == "no_public_ip")
        }
    }

    @Test func failuresNeverFailTheRequest() async throws {
        let cases: [(code: String, status: Int, body: String)] = [
            ("not_found", 404, #"{"success":false,"message":"Reserved range/Invalid IP address"}"#),
            ("invalid_api_key", 401, #"{"error":"invalid_api_key"}"#),
            ("missing_entitlement", 403, #"{"error":"missing_entitlement"}"#),
            ("rate_limit_exceeded", 429, #"{"error":"rate_limit_exceeded"}"#),
            ("runtime_unavailable", 503, #"{"error":"runtime_unavailable"}"#),
            ("http_500", 500, #"{"success":false,"message":"lookup error"}"#),
            ("http_302", 302, ""),
            ("http_404", 404, "<html>not found</html>"),
            ("bad_response", 200, "<html>"),
            ("bad_response", 200, "[1]"),
        ]
        for (code, status, body) in cases {
            try await withServer(shows(FakeAPI { _, _ in reply(status, body) })) { server in
                let info = try await server.info("91.0.0.1")
                #expect(info.error == code)
                #expect(info.countryCode == nil, "\(code)")
                #expect(info.data == nil, "\(code)")
            }
        }
    }

    @Test func aThrowingTransportIsANetworkErrorOrATimeout() async throws {
        struct Broken: Error {}
        try await withServer(shows(FakeAPI { _, _ in throw Broken() })) { server in
            let answer9 = try await server.info("91.0.0.1")
            #expect(answer9.error == "network_error")
        }
        try await withServer(shows(FakeAPI { _, _ in throw HTTPClientError.readTimeout })) { server in
            let answer10 = try await server.info("91.0.0.1")
            #expect(answer10.error == "timeout")
        }
    }

    @Test func aSlowAPIIsGivenUpOn() async throws {
        let api = FakeAPI { _, _ in
            try await Task.sleep(for: .seconds(30))
            return germanyReply()
        }
        try await withServer(shows(api) { $0.timeout = .milliseconds(100) }) { server in
            let answer11 = try await server.info("91.0.0.1")
            #expect(answer11.error == "timeout")
        }
    }

    @Test func theTimeLimitHoldsWhenTheTransportIgnoresCancellation() async throws {
        let gate = Gate()
        let api = FakeAPI { _, _ in
            await gate.wait()
            return germanyReply()
        }
        try await withServer(shows(api) { $0.timeout = .milliseconds(100) }) { server in
            let answer12 = try await server.info("91.0.0.1")
            #expect(answer12.error == "timeout")
            await gate.open()
        }
    }

    @Test(arguments: [401, 403, 429])
    func afterARefusalItStopsCalling(status: Int) async throws {
        let api = FakeAPI { _, _ in refusal(status, "rate_limit_exceeded") }
        try await withServer(shows(api)) { server in
            _ = try await server.info("91.0.0.1")
            let answer13 = try await server.info("91.0.0.2")
            #expect(answer13.error == "rate_limit_exceeded")
            #expect(api.calls.count == 1)
        }
    }

    @Test func afterABurstLimitItCallsAgainAboutASecondLater() async throws {
        let api = FakeAPI { n, _ in n == 1 ? refusal(429, "burst_limit_exceeded") : germanyReply() }
        try await withServer(shows(api)) { server in
            _ = try await server.info("91.0.0.1")
            try await Task.sleep(for: .milliseconds(1100))
            let answer14 = try await server.info("91.0.0.1")
            #expect(answer14.countryCode == "DE")
        }
    }

    @Test func aLateBurstRefusalDoesNotCutALongerPause() async throws {
        let api = FakeAPI { _, url in
            let burst = url.contains("91.0.0.2")
            try await Task.sleep(for: .milliseconds(burst ? 600 : 200))
            return refusal(429, burst ? "burst_limit_exceeded" : "rate_limit_exceeded")
        }
        try await withServer(shows(api)) { server in
            async let first = server.info("91.0.0.1")
            async let second = server.info("91.0.0.2")
            _ = try await [first, second]
            try await Task.sleep(for: .milliseconds(1100))
            let answer15 = try await server.info("91.0.0.3")
            #expect(answer15.error == "rate_limit_exceeded")
            #expect(api.calls.count == 2)
        }
    }

    @Test(arguments: [500, 429])
    func aKnownCountryIsKeptWhenALaterLookupFails(status: Int) async throws {
        let api = FakeAPI { n, _ in n == 1 ? germanyReply() : refusal(status, "rate_limit_exceeded") }
        try await withServer(shows(api) { $0.cacheTTL = .zero }) { server in
            for _ in 0..<3 {
                let answer16 = try await server.info("91.0.0.1")
                #expect(answer16.countryCode == "DE")
            }
        }
    }

    @Test func errorsNeverContainTheKey() async throws {
        struct Leaky: Error { let message = "bad header: secret-key-123" }
        let errors = Box<IPWhoError>()
        let api = FakeAPI { _, _ in throw Leaky() }
        try await withServer(shows(api, errors: errors) { $0.apiKey = "secret-key-123" }) { server in
            let reply = try await server.get("91.0.0.1")
            try await eventually { errors.count > 0 }
            #expect(!"\(reply.body) \(errors.values)".contains("secret-key-123"))
            #expect(errors.values.first?.code == "network_error")
        }
    }

    @Test func anErrorHookThatThrowsOrHangsDoesNotTouchTheRequest() async throws {
        struct Down: Error {}
        let hooks: [@Sendable (IPWhoError) async throws -> Void] = [
            { _ in throw Down() },
            { _ in try await Task.sleep(for: .seconds(30)) },
        ]
        for hook in hooks {
            try await withServer(shows(FakeAPI { _, _ in reply(500) }) { $0.onError = hook }) { server in
                let started = ContinuousClock.now
                let answer17 = try await server.info("91.0.0.1")
                #expect(answer17.error == "http_500")
                let answer18 = try await server.info("91.0.0.2")
                #expect(answer18.error == "http_500")
                #expect(ContinuousClock.now - started < .seconds(5))
            }
        }
    }

    @Test func warnsOnceWhenAForwardedRequestHasNoPublicAddress() async throws {
        let errors = Box<IPWhoError>()
        try await withServer(shows(FakeAPI(), errors: errors)) { server in
            _ = try await server.info()
            try await Task.sleep(for: .milliseconds(50))
            #expect(errors.count == 0)  // local development: nothing forwarded, nothing to say
            _ = try await server.info("10.0.0.1")
            _ = try await server.info("10.0.0.2")
            try await eventually { errors.count > 0 }
            try await Task.sleep(for: .milliseconds(50))
            #expect(errors.count == 1)
            #expect(errors.values.first?.message.contains("trustedProxies") == true)
        }
    }

    @Test func setupMistakesFailAtStartWithoutQuotingTheKey() async throws {
        let app = try await Application.make(.testing)
        let mistakes: [(String, (inout IPWhoConfiguration) -> Void)] = [
            ("IPWHO_API_KEY", { $0.apiKey = nil }),
            ("IPWHO_API_KEY", { $0.apiKey = "  " }),
            ("character", { $0.apiKey = "secret\nkey" }),
            ("timeout", { $0.timeout = .zero }),
            ("timeout", { $0.timeout = .seconds(7200) }),
            ("cacheTTL", { $0.cacheTTL = .seconds(-1) }),
            ("maxEntries", { $0.maxEntries = 0 }),
            ("trustedProxies", { $0.trustedProxies = -1 }),
        ]
        for (expected, mistake) in mistakes {
            do {
                _ = try IPWhoMiddleware(app) {
                    $0.apiKey = "k"
                    mistake(&$0)
                }
                Issue.record("\(expected): accepted")
            } catch let error as IPWhoConfigurationError {
                #expect(error.description.contains(expected))
                #expect(!error.description.contains("secret"))
            }
        }
        try await app.asyncShutdown()
    }

    @Test func theTransportStaysOpenUntilTheServerHasStopped() async throws {
        struct AtShutdown: LifecycleHandler {
            let work: @Sendable (Application) async -> Void
            func shutdownAsync(_ application: Application) async { await work(application) }
        }
        let api = FakeAPI()
        let port = Box<Int>()
        let seen = Box<String>()
        let client = HTTPClient(eventLoopGroupProvider: .singleton)
        let app = try await Application.make(.testing)
        // Registered first, so it runs after anything registered later, with the
        // server still answering.
        app.lifecycle.use(
            AtShutdown { application in
                let server = TestServer(port: port.values.first ?? 0, client: client)
                let info = try? await server.info("91.0.0.1")
                let state = api.isShutDown ? "shut down" : "open"
                seen.add("\(info?.countryCode ?? "no country"), transport \(state)")
                await application.server.shutdown()
            })
        try addLookup(app, api)
        addShowRoutes(app)
        try await app.asyncBoot()
        try await app.server.start(address: .hostname("127.0.0.1", port: 0))
        port.add(app.http.server.shared.localAddress?.port ?? 0)
        try await app.asyncShutdown()
        #expect(seen.values == ["DE, transport open"])
        try await eventually { api.isShutDown }
        try await client.shutdown()
    }

    @Test func theTransportIsShutDownAfterTheBlockingShutdownToo() throws {
        let api = FakeAPI()
        let app = Application(.testing)
        try addLookup(app, api)
        app.shutdown()
        for _ in 0..<300 where !api.isShutDown {
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(api.isShutDown)
    }

    @Test func aSetupMistakeWithATransportStillGivesTheMessage() async throws {
        let app = try await Application.make(.testing)
        let api = FakeAPI()
        // The real transport: its client must be shut down, or a debug build stops
        // before anyone reads the message.
        let transports: [@Sendable () -> any IPWhoTransport] = [
            { IPWhoHTTPClientTransport { $0.proxy = .server(host: "127.0.0.1", port: 3128) } },
            { api },
        ]
        for transport in transports {
            do {
                _ = try IPWhoMiddleware(app) {
                    $0.apiKey = ""
                    $0.transport = transport()
                }
                Issue.record("accepted")
            } catch let error as IPWhoConfigurationError {
                #expect(error.description.contains("IPWHO_API_KEY"))
            }
        }
        try await eventually { api.isShutDown }
        try await app.asyncShutdown()
    }

    @Test func anApplicationsOwnTestSuiteRunsWithoutCallingTheAPI() async throws {
        let app = try await Application.make(.testing)
        app.middleware.use(try IPWhoMiddleware(app) { $0.apiKey = "test" })
        app.get { req -> String in req.ipwho?.error ?? "none" }
        // In-memory requests have no address, so nothing is sent.
        try await app.testing().test(
            .GET, "/",
            afterResponse: { res async in
                #expect(String(buffer: res.body) == "no_public_ip")
            })
        try await app.asyncShutdown()
    }

    @Test func noMoreThan100CallsRunAtOnce() async throws {
        let gate = Gate()
        let api = FakeAPI { _, _ in
            await gate.wait()
            return germanyReply()
        }
        let client = IPWhoClient(
            key: "k", timeout: .milliseconds(500), cacheTTL: .seconds(3600), maxEntries: 10_000, transport: api,
            onError: { _ in })
        let first: [String?] = await withTaskGroup(of: String?.self) { group in
            for n in 1...IPWhoClient.maxInFlight {
                group.addTask { await client.lookup(PublicIP("91.0.0.\(n)")!).error }
            }
            var errors: [String?] = []
            for await error in group { errors.append(error) }
            return errors
        }
        #expect(first.allSatisfy { $0 == "timeout" })
        // They timed out but the transport has not returned, so no more are started.
        let answer19 = await client.lookup(PublicIP("91.0.1.1")!)
        #expect(answer19.error == "network_error")
        #expect(api.calls.count == IPWhoClient.maxInFlight)
        await gate.open()
        try await Task.sleep(for: .milliseconds(300))
        let answer20 = await client.lookup(PublicIP("91.0.1.2")!)
        #expect(answer20.countryCode == "DE")
    }
}

/// The default transport against a local server.
@Suite(.serialized)
struct TransportTests {
    private func localServer(
        hits: Box<String>,
        test: (String) async throws -> Void
    ) async throws {
        try await withServer({ app in
            app.get("redirect") { req -> Response in
                hits.add("redirect \(req.headers.first(name: "X-API-Key") ?? "") \(req.headers.first(name: "User-Agent") ?? "")")
                return Response(status: .found, headers: ["location": "/target"])
            }
            app.get("target") { _ -> String in
                hits.add("target")
                return "followed"
            }
            app.get("slow") { _ -> Response in
                // Headers at once, the body late: the limit must cover the body too.
                Response(
                    body: .init(managedAsyncStream: { writer in
                        try await writer.write(.buffer(ByteBuffer(string: "{")))
                        try await Task.sleep(for: .seconds(3))
                    }))
            }
        }) { server in
            try await test("http://127.0.0.1:\(server.port)")
        }
    }

    @Test func sendsTheHeadersAndDoesNotFollowRedirects() async throws {
        let hits = Box<String>()
        // Even a configuration that asks for redirects does not get them.
        let transport = IPWhoHTTPClientTransport { $0.redirectConfiguration = .follow(max: 5, allowCycles: false) }
        try await localServer(hits: hits) { base in
            let response = try await transport.get(
                url: "\(base)/redirect", headers: ["X-API-Key": "test-key", "User-Agent": "ipwho-vapor/0.1.0"])
            #expect(response.status == 302)
        }
        #expect(hits.values == ["redirect test-key ipwho-vapor/0.1.0"])
        try await transport.shutdown()
    }

    @Test func theTimeLimitCoversASlowBody() async throws {
        let transport = IPWhoHTTPClientTransport()
        try await localServer(hits: Box()) { base in
            let client = IPWhoClient(
                key: "k", timeout: .milliseconds(200), cacheTTL: .zero, maxEntries: 10,
                transport: Rerouted(transport: transport, url: "\(base)/slow"), onError: { _ in })
            let started = ContinuousClock.now
            let answer21 = await client.lookup(PublicIP("91.0.0.1")!)
            #expect(answer21.error == "timeout")
            #expect(ContinuousClock.now - started < .seconds(2))
        }
        try await transport.shutdown()
    }
}

/// Sends every call to one local address.
private struct Rerouted: IPWhoTransport {
    let transport: IPWhoHTTPClientTransport
    let url: String

    func get(url _: String, headers: [String: String]) async throws -> IPWhoResponse {
        try await transport.get(url: url, headers: headers)
    }
}

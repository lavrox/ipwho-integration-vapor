import AsyncHTTPClient
import Foundation
import NIOConcurrencyHelpers
import NIOCore

let ipwhoVersion = "0.1.0"

private let apiURL = "https://api.ipwho.org/ip/"
private let fields = "geoLocation,timezone,currency,security"

/// The cache, the pause after a refusal, and the calls to the API. A lookup never throws.
actor IPWhoClient {
    /// The most calls running at once, so a transport or name server that hangs can't
    /// pile them up.
    static let maxInFlight = 100

    private struct Entry {
        var result: IPWhoInfo?
        var known: IPWhoInfo?  // the last real answer
        var expiresAt: ContinuousClock.Instant?
        var pending: Task<IPWhoInfo, Never>?  // set while a lookup is running
        var sequence: UInt64 = 0
    }

    private struct Outcome {
        var info: IPWhoInfo
        var ttl: Duration
        var answered = false
        var failure: IPWhoError?
    }

    private enum Reply: Sendable {
        case replied(IPWhoResponse)
        case timedOut
        case failed
    }

    private let headers: [String: String]
    private let timeout: Duration
    private let cacheTTL: Duration
    private let maxEntries: Int
    private let transport: any IPWhoTransport
    private let onError: @Sendable (IPWhoError) async throws -> Void
    private let clock = ContinuousClock()

    private var cache: [String: Entry] = [:]
    private var order: [(key: String, sequence: UInt64)] = []  // oldest first, from `head`
    private var head = 0
    private var sequence: UInt64 = 0
    private var inFlight = 0
    private var pausedUntil: ContinuousClock.Instant?
    private var pausedCode = ""

    init(
        key: String,
        timeout: Duration,
        cacheTTL: Duration,
        maxEntries: Int,
        transport: any IPWhoTransport,
        onError: @escaping @Sendable (IPWhoError) async throws -> Void
    ) {
        headers = ["X-API-Key": key, "User-Agent": "ipwho-vapor/\(ipwhoVersion)"]
        self.timeout = timeout
        self.cacheTTL = cacheTTL
        self.maxEntries = maxEntries
        self.transport = transport
        self.onError = onError
    }

    /// Calls the error hook on its own, so one that throws or hangs takes no request with it.
    nonisolated func report(_ error: IPWhoError) {
        let hook = onError
        Task.detached {
            try? await hook(error)
        }
    }

    func lookup(_ ip: PublicIP) async -> IPWhoInfo {
        var info = await find(ip)
        // Addresses in one IPv6 block share an answer, so put this visitor's own on it.
        info.ip = ip.text
        return info
    }

    private func find(_ ip: PublicIP) async -> IPWhoInfo {
        let key = ip.cacheKey
        let entry = cache[key]
        let now = clock.now
        // Requests that arrive together share one lookup.
        if let pending = entry?.pending { return await pending.value }
        if let result = entry?.result, let expiresAt = entry?.expiresAt, now < expiresAt { return result }
        // The last real answer is used when a new lookup can't be made.
        if let until = pausedUntil, now < until { return entry?.known ?? .unanswered(pausedCode) }
        if inFlight >= Self.maxInFlight {
            report(
                IPWhoError(
                    code: "network_error", status: nil,
                    message: "ipwho: \(Self.maxInFlight) lookups are still in progress, so no more are started"))
            return entry?.known ?? .unanswered("network_error")
        }
        inFlight += 1  // given back when the transport returns
        sequence += 1
        let id = sequence
        let known = entry?.known
        cache[key] = Entry(result: entry?.result, known: known, expiresAt: nil, pending: nil, sequence: id)
        remember(key, id)
        let text = ip.text
        let task = Task { await self.refresh(key: key, sequence: id, ip: text, known: known) }
        cache[key]?.pending = task
        return await task.value
    }

    /// Keeps at most `maxEntries` addresses, dropping the oldest.
    private func remember(_ key: String, _ id: UInt64) {
        order.append((key, id))
        while cache.count > maxEntries, head < order.count {
            let oldest = order[head]
            head += 1
            if cache[oldest.key]?.sequence == oldest.sequence { cache[oldest.key] = nil }
        }
        if order.count > 2 * cache.count + 1024 {
            order = order[head...].filter { cache[$0.key]?.sequence == $0.sequence }
            head = 0
        }
    }

    private func refresh(key: String, sequence: UInt64, ip: String, known: IPWhoInfo?) async -> IPWhoInfo {
        let outcome = await fetch(ip)
        let real = outcome.answered ? outcome.info : known
        // A failure doesn't turn a known country into an unknown one.
        let result = real ?? outcome.info
        if cache[key]?.sequence == sequence {
            // A ttl of zero means "ask again next time".
            cache[key] = Entry(
                result: result, known: real, expiresAt: clock.now + outcome.ttl, pending: nil, sequence: sequence)
        }
        if let failure = outcome.failure { report(failure) }
        return result
    }

    private func release() {
        inFlight -= 1
    }

    /// One call with a time limit that holds for connecting, name lookup and the body,
    /// even if the transport ignores cancellation.
    private func callInTime(_ url: String) async -> Reply {
        let transport = self.transport
        let headers = self.headers
        let timeout = self.timeout
        return await withCheckedContinuation { (continuation: CheckedContinuation<Reply, Never>) in
            let once = ResumeOnce(continuation)
            let call = Task.detached { () -> Reply in
                do {
                    return .replied(try await transport.get(url: url, headers: headers))
                } catch {
                    // The error is not passed on: it could carry request details.
                    return Self.isTimeout(error) ? .timedOut : .failed
                }
            }
            let timer = Task.detached {
                do {
                    try await Task.sleep(for: timeout)
                } catch {
                    return
                }
                once.resume(.timedOut)
                call.cancel()
            }
            Task.detached {
                let reply = await call.value
                await self.release()
                timer.cancel()
                once.resume(reply)
            }
        }
    }

    private static func isTimeout(_ error: any Error) -> Bool {
        if let error = error as? HTTPClientError {
            return error == .deadlineExceeded || error == .connectTimeout || error == .readTimeout
        }
        if let error = error as? ChannelError, case .connectTimeout = error { return true }
        return false
    }

    private func fetch(_ ip: String) async -> Outcome {
        switch await callInTime("\(apiURL)\(ip)?get=\(fields)") {
        case .replied(let response): return read(response)
        case .timedOut: return failed("timeout", ttl: .seconds(60))
        case .failed: return failed("network_error", ttl: .seconds(60))
        }
    }

    private func read(_ response: IPWhoResponse) -> Outcome {
        let status = response.status
        let body = try? JSONDecoder().decode(IPWhoJSON.self, from: response.body)
        let success = body?["success"]?.bool
        if status == 200, success == true, case .object(let data)? = body?["data"] {
            return Outcome(info: .answered(data), ttl: cacheTTL, answered: true)
        }
        // Only the API's own "no such address" reply counts. Any other 404 (a proxy
        // or routing fault) is a failure that is tried again.
        if status == 404, success == false {
            return Outcome(info: .unanswered("not_found"), ttl: cacheTTL, answered: true)
        }
        var code = status == 200 ? "bad_response" : "http_\(status)"
        if let error = body?["error"]?.string, !error.isEmpty { code = error }
        if status == 401 || status == 403 || status == 429 {
            pause(code)
            return failed(code, ttl: .zero, status: status)
        }
        return failed(code, ttl: .seconds(60), status: status)
    }

    private func pause(_ code: String) {
        let wait: Duration = code == "burst_limit_exceeded" ? .seconds(1) : .seconds(60)
        let until = clock.now + wait
        // A short pause arriving late must not cut a longer one.
        if let current = pausedUntil, current >= until { return }
        pausedUntil = until
        pausedCode = code
    }

    private func failed(_ code: String, ttl: Duration, status: Int? = nil) -> Outcome {
        let detail = status.map { ", HTTP \($0)" } ?? ""
        let failure = IPWhoError(code: code, status: status, message: "ipwho: lookup failed (\(code)\(detail))")
        return Outcome(info: .unanswered(code), ttl: ttl, failure: failure)
    }
}

/// Resumes a continuation with whichever of the call and the timer comes first.
private final class ResumeOnce<Value: Sendable>: Sendable {
    private let continuation: NIOLockedValueBox<CheckedContinuation<Value, Never>?>

    init(_ continuation: CheckedContinuation<Value, Never>) {
        self.continuation = NIOLockedValueBox(continuation)
    }

    func resume(_ value: Value) {
        let waiting = continuation.withLockedValue { stored -> CheckedContinuation<Value, Never>? in
            defer { stored = nil }
            return stored
        }
        waiting?.resume(returning: value)
    }
}

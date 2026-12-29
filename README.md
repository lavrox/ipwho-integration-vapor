# IPWhoVapor

IP geolocation middleware for [Vapor](https://vapor.codes), using the [IPWho.org](https://www.ipwho.org) IP geolocation API. Add one middleware and each request carries the visitor's country, currency, time zone and VPN and Tor flags. Block or allow countries on any route group with one more.

Needs Vapor 4.122 or later (not Vapor 5). CI tests Vapor 4.122 with Swift 6.2 and 6.4 on Linux. It needs nothing beyond Vapor and the packages Vapor already uses.

## Install

In `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/lavrox/ipwho-integration-vapor.git", from: "0.1.0")
],
targets: [
    .executableTarget(name: "App", dependencies: [
        .product(name: "IPWhoVapor", package: "ipwho-integration-vapor")
    ])
]
```

Until the first release, install from GitHub's `main` branch: `.package(url: "https://github.com/lavrox/ipwho-integration-vapor.git", branch: "main")`.

## Set up

Get an API key from the [free plan](https://www.ipwho.org/free-plan) (2,000 lookups a day, no card), and keep it on your server:

```bash
export IPWHO_API_KEY=your-key
```

The application does not start without a key, in your tests too. Any non-empty value will do there: a test request from your own machine has no public address, so nothing is sent.

## Use

```swift
import IPWhoVapor
import Vapor

func configure(_ app: Application) throws {
    // Behind your own proxy, set trustedProxies: see "Behind a proxy".
    app.middleware.use(try IPWhoMiddleware(app)) // sets request.ipwho

    app.get { req -> String in
        let visitor = req.ipwho
        return "\(visitor?.countryCode ?? "-") \(visitor?.currency ?? "-") \(visitor?.timezone ?? "-")"
    }

    let shop = app.grouped(try IPWhoCountryRule(block: ["AQ"]))
    shop.get("shop") { _ in "Shop" }

    let members = app.grouped(try IPWhoCountryRule(allow: ["AU", "NZ"]))
    members.get("members") { _ in "Members" }
}
```

## What `request.ipwho` holds

For the address `91.0.0.1`:

| Value | Example | |
| --- | --- | --- |
| `ip` | `"91.0.0.1"` | The public address that was looked up. |
| `countryCode` | `"DE"` | Two-letter country code. |
| `country` | `"Germany"` | |
| `isEU` | `true` | Is the country in the EU. |
| `currency` | `"EUR"` | The currency of the country. |
| `timezone` | `"Europe/Berlin"` | IANA time zone name. |
| `isVpn` | `false` | VPN flag. |
| `isTor` | `false` | Tor flag. |
| `data` | `data?["geoLocation"]?["postal_Code"]?.string` | The API's reply as `IPWhoJSON`, with its own key names. |
| `error` | `nil` | Why there is no answer, if there is none. |

`request.ipwho` is nil only where the middleware has not run. Any value in it can be nil. `region` and `city` often are. Location from an IP address is an estimate, and a visitor using a VPN can appear to be in another country. The VPN and Tor flags are basic signals, not a fraud check.

## Block or allow countries

`IPWhoCountryRule` is middleware too. `IPWhoMiddleware` must run before it; without it a guarded route answers 500, never the page.

```swift
app.grouped(try IPWhoCountryRule(block: ["AQ"]))                                      // 403 for these
app.grouped(try IPWhoCountryRule(block: ["AQ"], status: .unavailableForLegalReasons)) // your own status
app.grouped(try IPWhoCountryRule(allow: ["AU"], blockUnknown: true))                  // only these
app.grouped(try IPWhoCountryRule(block: ["AQ"], onBlock: { req in
    req.redirect(to: "/not-available")                                                // your own response
}))
app.middleware.use(try IPWhoCountryRule(block: ["AQ"]))                               // every request
```

- A rule covers the routes registered on its group, and on groups made from it, however the URL is spelled. A refused WebSocket gets the refusal before the upgrade.
- **Rules follow your route groups, not URL text.** A route registered somewhere else is not covered, even if its path starts the same way.
- Rules on nested groups add up.
- Middleware run in the order you group them. Put the rule before your authenticators: middleware grouped earlier can answer (a login redirect, for example) before the rule runs. `app.middleware.use` runs before any group's.
- **A group's rule does not cover static files.** `FileMiddleware` serves them before any group's middleware. To guard files, add the rule with `app.middleware.use`, after `IPWhoMiddleware` and before `FileMiddleware`.
- A refusal is marked `Cache-Control: private, no-store`. If a CDN or page cache answers without running your app, your rules don't run, so don't let it cache the pages you guard.

## When there is no answer

**By default, a visitor whose country is unknown is let through**, by both `block` and `allow`. This includes the case where your daily lookups have run out. Pass `blockUnknown: true` to refuse unknown visitors instead. That also refuses visitors on your own machine or private network, and every new visitor while lookups can't be made.

A country that is already known stays known: if a later lookup for that address fails or is refused, the last answer is used.

A failed lookup never fails the request (an error thrown by your own `getIP` or `skip` goes to Vapor's error handling). `request.ipwho?.error` says what happened:

| `error` | Meaning |
| --- | --- |
| `no_public_ip` | The address is private, local or missing. Nothing was sent. |
| `not_found` | The API does not recognise the address. |
| `skipped` | Your `skip` function returned true. |
| `timeout`, `network_error`, `bad_response`, `http_500`, `runtime_unavailable` and similar | The lookup failed. It is tried again after a minute. |
| `invalid_api_key`, `missing_entitlement`, `rate_limit_exceeded`, `burst_limit_exceeded` and other [API refusals](https://www.ipwho.org/docs/gettingstarted/errors) (401, 403, 429) | The API refused. The middleware stops calling for a minute (a second for the burst limit), then tries again. |

Failures are logged as warnings. Set `onError` to send them elsewhere. Your key is never in them.

## Behind a proxy

Vapor has no trusted-proxy setting, so the middleware has one. By default it looks up the address of the connection and reads no forwarded header. Behind a proxy or load balancer, say how many you control:

```swift
app.middleware.use(try IPWhoMiddleware(app) { $0.trustedProxies = 1 })
```

The visitor's address is then taken that many places from the right of `X-Forwarded-For`, counting every header line. Too low, and every visitor looks like your proxy: they all get no country, or the proxy's country, and no error says so. Too high, and a visitor can choose their own address and get past your rules. With no proxy, leave it at 0.

Don't pass Vapor's `request.peerAddress` to `getIP`: it believes `Forwarded` and `X-Forwarded-For` from anyone.

On a host that puts the address in its own header, set `getIP`:

```swift
app.middleware.use(try IPWhoMiddleware(app) {
    $0.getIP = { $0.headers.first(name: "CF-Connecting-IP") } // only if Cloudflare is in front
})
```

The guide to [a visitor's real IP address](https://www.ipwho.org/guides/get-visitor-ip-address) covers common hosts.

## Lookups and caching

Each new visitor address uses one lookup (IPv6 addresses in the same /64 share one). The answer is kept in memory for 24 hours, and requests that arrive together share one lookup. A restart empties the cache, and each process keeps its own. Bots have IP addresses too, so count their traffic when you choose a plan.

The middleware has an HTTP client of its own, which follows no redirects; `app.http.client` is not changed. At most 100 calls run at once; beyond that a new address gets `network_error` until one finishes.

## Options

```swift
app.middleware.use(try IPWhoMiddleware(app) {
    $0.timeout = .seconds(1)
    $0.skip = { $0.route?.path.string == "health" }
})
```

| Option | Default | |
| --- | --- | --- |
| `apiKey` | `IPWHO_API_KEY` | Sent in the `X-API-Key` header, never in the URL. |
| `timeout` | 1.5 seconds | Longest a request waits for a lookup. |
| `cacheTTL` | 24 hours | How long an answer is kept. |
| `maxEntries` | `10000` | Most addresses kept in memory. |
| `trustedProxies` | `0` | Proxies you control in front of the app. |
| `getIP(request)` | none | Where the visitor's address comes from, instead of the connection and `trustedProxies`. |
| `skip(request)` | none | Return true to make no lookup. Country rules then treat the country as unknown, so don't skip what you guard. |
| `onError(error)` | a warning in the log | Has `error.code` and `error.status`. |
| `transport` | `IPWhoHTTPClientTransport()` | For tests, or a proxy: `IPWhoHTTPClientTransport { $0.proxy = .server(host: "proxy", port: 3128) }`. |

## Privacy

The middleware sends visitors' IP addresses to IPWho.org. IP addresses can be personal data, so say so in your privacy notice.

## Links

- [IPWho.org](https://www.ipwho.org)
- [Free API key](https://www.ipwho.org/free-plan)
- [API documentation](https://www.ipwho.org/docs)
- [Source](https://github.com/lavrox/ipwho-integration-vapor)

Built and run by [Lavrox](https://lavrox.com). MIT licence.

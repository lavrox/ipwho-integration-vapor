import Foundation

/// A public address, read without ever asking a name server.
struct PublicIP: Sendable, Equatable {
    let text: String
    /// IPv4 addresses are cached one by one; IPv6 addresses by their /64, the block
    /// one connection usually gets.
    let cacheKey: String

    /// Nil when the value is not an address, or is private, local or reserved.
    init?(_ value: String?) {
        guard let value, value.utf8.count <= 128 else { return nil }
        var ip = Self.stripped(value.trimmingCharacters(in: .whitespaces))
        if let zone = ip.firstIndex(of: "%") { ip = String(ip[..<zone]) }
        guard var bytes = Self.parse(ip) else { return nil }
        // An IPv4 address written as IPv6, in any spelling, is looked up as IPv4.
        if bytes.count == 16, bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xff, bytes[11] == 0xff {
            bytes = Array(bytes[12..<16])
            ip = bytes.map { String($0) }.joined(separator: ".")
        }
        // Private and reserved ranges have no location, and asking about them still
        // uses a lookup, so these are not sent.
        if Self.notPublic.contains(where: { $0.contains(bytes) }) { return nil }
        text = ip
        if bytes.count == 4 {
            cacheKey = ip
        } else {
            cacheKey = bytes[0..<8].map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined() + "/64"
        }
    }

    /// Some load balancers add a port: 203.0.113.7:5555 or [2001:db8::1]:5555.
    private static func stripped(_ value: String) -> String {
        if value.hasPrefix("["), let close = value.lastIndex(of: "]") {
            let rest = value[value.index(after: close)...]
            if rest.isEmpty || (rest.hasPrefix(":") && digits(rest.dropFirst())) {
                return String(value[value.index(after: value.startIndex)..<close])
            }
            return value
        }
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 2, parts[0].contains("."), digits(parts[1]) {
            return String(parts[0])
        }
        return value
    }

    private static func digits(_ text: Substring) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
    }

    /// 4 or 16 bytes, or nil when the text is not an address.
    static func parse(_ ip: String) -> [UInt8]? {
        ip.contains(":") ? parseIPv6(ip) : parseIPv4(Substring(ip))
    }

    private static func parseIPv4(_ ip: Substring) -> [UInt8]? {
        let parts = ip.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var bytes: [UInt8] = []
        for part in parts {
            guard digits(part), part.utf8.count <= 3, part == "0" || !part.hasPrefix("0"), let byte = UInt8(part) else {
                return nil
            }
            bytes.append(byte)
        }
        return bytes
    }

    private static func parseIPv6(_ ip: String) -> [UInt8]? {
        let halves = ip.components(separatedBy: "::")
        guard halves.count <= 2 else { return nil }
        let gap = halves.count == 2
        guard let head = groups(halves[0], atEnd: !gap),
            let tail = gap ? groups(halves[1], atEnd: true) : []
        else { return nil }
        let count = head.count + tail.count
        guard gap ? count <= 7 : count == 8 else { return nil }
        let all = head + [UInt16](repeating: 0, count: 8 - count) + tail
        return all.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xff)] }
    }

    private static func groups(_ part: String, atEnd: Bool) -> [UInt16]? {
        if part.isEmpty { return [] }
        let tokens = part.split(separator: ":", omittingEmptySubsequences: false)
        var groups: [UInt16] = []
        for (index, token) in tokens.enumerated() {
            if atEnd, index == tokens.count - 1, token.contains(".") {
                guard let v4 = parseIPv4(token) else { return nil }
                groups.append(UInt16(v4[0]) << 8 | UInt16(v4[1]))
                groups.append(UInt16(v4[2]) << 8 | UInt16(v4[3]))
            } else {
                guard (1...4).contains(token.utf8.count), token.allSatisfy({ $0.isASCII && $0.isHexDigit }),
                    let group = UInt16(token, radix: 16)
                else { return nil }
                groups.append(group)
            }
        }
        return groups
    }

    private struct Prefix: Sendable {
        let network: [UInt8]
        let bits: Int

        func contains(_ address: [UInt8]) -> Bool {
            guard address.count == network.count else { return false }
            return (0..<bits).allSatisfy { bit in
                let mask = UInt8(0x80) >> (bit % 8)
                return address[bit / 8] & mask == network[bit / 8] & mask
            }
        }
    }

    private static let notPublic: [Prefix] = [
        "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16",
        "172.16.0.0/12", "192.168.0.0/16", "192.0.0.0/24", "192.0.2.0/24", "198.18.0.0/15",
        "198.51.100.0/24", "203.0.113.0/24", "224.0.0.0/4", "240.0.0.0/4", "::/128",
        "::1/128", "64:ff9b::/96", "2001:db8::/32", "fc00::/7", "fe80::/10", "ff00::/8",
    ].map { prefix in
        let parts = prefix.split(separator: "/")
        return Prefix(network: parse(String(parts[0]))!, bits: Int(parts[1])!)
    }
}

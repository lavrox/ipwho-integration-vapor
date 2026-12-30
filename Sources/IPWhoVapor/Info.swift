import Vapor

/// What is known about a visitor's address. Any value can be nil; ``error`` says why
/// when there is no answer.
public struct IPWhoInfo: Sendable, Equatable, Content {
    /// The public address that was looked up.
    public var ip: String?
    /// Two-letter country code.
    public var countryCode: String?
    public var country: String?
    /// Is the country in the EU. Nil when there is no country.
    public var isEU: Bool?
    public var currency: String?
    /// IANA time zone name.
    public var timezone: String?
    public var isVpn: Bool?
    public var isTor: Bool?
    /// The API's `data`, with its own key names, without `timezone.current_time`.
    public var data: IPWhoJSON?
    /// Nil when the API answered.
    public var error: String?

    static func unanswered(_ error: String) -> IPWhoInfo {
        IPWhoInfo(error: error)
    }

    static func answered(_ reply: [String: IPWhoJSON]) -> IPWhoInfo {
        var data = reply
        // current_time is the time of the lookup; kept in a cache it would be wrong.
        if case .object(var zone)? = data["timezone"] {
            zone["current_time"] = nil
            data["timezone"] = .object(zone)
        }
        let geo = data["geoLocation"]
        let security = data["security"]
        let code = geo?["countryCode"]?.string
        let countryCode = code?.isEmpty == false ? code : nil
        return IPWhoInfo(
            countryCode: countryCode,
            country: geo?["country"]?.string,
            // With no country the API can still say is_in_eu: true, so it is not trusted.
            isEU: countryCode == nil ? nil : geo?["is_in_eu"]?.bool,
            currency: data["currency"]?["code"]?.string,
            timezone: data["timezone"]?["time_zone"]?.string,
            isVpn: security?["isVpn"]?.bool,
            isTor: security?["isTor"]?.bool,
            data: .object(data)
        )
    }
}

/// A JSON value, as the API sent it.
public enum IPWhoJSON: Sendable, Equatable, Codable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([IPWhoJSON])
    case object([String: IPWhoJSON])

    /// The value of a key, when this is an object.
    public subscript(key: String) -> IPWhoJSON? {
        if case .object(let object) = self { return object[key] }
        return nil
    }

    public var string: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var bool: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var int: Int? {
        if case .int(let value) = self { return value }
        return nil
    }

    public var double: Double? {
        if case .double(let value) = self { return value }
        if case .int(let value) = self { return Double(value) }
        return nil
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([IPWhoJSON].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: IPWhoJSON].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

/// A lookup that failed, or a warning. It never contains your key.
public struct IPWhoError: Error, Sendable, CustomStringConvertible {
    public let code: String
    /// The HTTP status, when the API replied.
    public let status: Int?
    public let message: String

    public var description: String { message }
}

/// A setup mistake.
public struct IPWhoConfigurationError: Error, Sendable, CustomStringConvertible {
    public let description: String
}

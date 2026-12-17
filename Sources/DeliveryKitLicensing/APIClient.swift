import Foundation

/// What the seller offers right now, from `GET /offer`.
public struct Offer: Sendable, Equatable {
    /// Days of free trial; 0 when the app has to be bought first.
    public let trialDays: Int
    /// Whether a trial needs a verified email (``LicenseManager/requestTrialCode(email:)``).
    public let trialRequiresEmail: Bool
    /// Days after buying in which the buyer can refund themselves, if the seller set one.
    public let refundDays: Int?
    /// The product page to send people to, if one is published.
    public let purchaseURL: URL?

    public init(trialDays: Int, trialRequiresEmail: Bool = false, refundDays: Int? = nil, purchaseURL: URL? = nil) {
        self.trialDays = trialDays
        self.trialRequiresEmail = trialRequiresEmail
        self.refundDays = refundDays
        self.purchaseURL = purchaseURL
    }
}

/// Where the paid time behind a license stands, from `POST /activation/renewal`.
public struct Renewal: Sendable, Equatable {
    /// `prepaid` (sold by the year) or `subscription`.
    public let kind: String
    /// `active`, `ending_soon` or `ended` for a prepaid year; `active`, `cancelling`, `past_due` or `ended`
    /// for a subscription.
    public let state: String
    /// When the paid time ends, if known.
    public let endsAt: Date?
    /// The returning-buyer discount the seller set, if any.
    public let discountPercent: Int?
    /// A link the buyer can open to renew with nothing to type; nil when there is nowhere to send them.
    public let url: URL?
}

/// DeliveryKit's answer to `POST /activation/verify`: whether a license still stands. Changes nothing.
public struct ServerVerification: Sendable, Equatable {
    public let isValid: Bool
    /// `license` or `trial`, when valid.
    public let kind: License.Kind?
    /// When the license expires, when valid.
    public let expiresAt: Date?
    /// Why not, when not valid: `not_a_license`, `expired`, `deactivated` or `purchase_no_longer_valid`.
    public let reason: RejectionReason?
}

/// A raw HTTP answer from the licensing API.
struct APIResponse: Sendable {
    let status: Int
    let json: [String: any Sendable]
    let retryAfter: TimeInterval?

    subscript(key: String) -> (any Sendable)? { json[key] }
    func string(_ key: String) -> String? { json[key] as? String }
    var reason: RejectionReason? { string("reason").map(RejectionReason.init(rawValue:)) }

    /// The typed error for any answer that is not a success.
    var error: DeliveryKitError {
        switch status {
        case 403: return reason.map(DeliveryKitError.rejected) ?? .unexpectedResponse(status: status)
        case 404: return .unavailable
        case 422:
            let errors = json["errors"] as? [String: [String]] ?? [:]
            // The fields the guides name first, then any other that failed validation.
            let field = ["code", "device"].first { errors[$0]?.isEmpty == false } ?? errors.keys.sorted().first
            let message = field.flatMap { errors[$0]?.first } ?? string("message") ?? "That didn't work. Try again."
            return .invalidRequest(field: field ?? "", message: message)
        case 429: return .rateLimited(retryAfter: retryAfter)
        case 500...599: return .serverError(status: status, retryAfter: retryAfter)
        default: return .unexpectedResponse(status: status)
        }
    }
}

/// Speaks DeliveryKit's licensing API over `URLSession`.
struct APIClient: Sendable {
    let baseURL: URL
    let session: URLSession
    let buildVersion: String?
    let clock: LicenseClock

    func get(_ path: String) async throws(DeliveryKitError) -> APIResponse {
        try await send(path, method: "GET", body: nil)
    }

    func post(_ path: String, _ body: [String: String], sendsBuildVersion: Bool = false) async throws(DeliveryKitError) -> APIResponse {
        var body = body
        if sendsBuildVersion, let buildVersion, !buildVersion.isEmpty { body["build_version"] = buildVersion }
        return try await send(path, method: "POST", body: body)
    }

    private func send(_ path: String, method: String, body: [String: String]?) async throws(DeliveryKitError) -> APIResponse {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            throw .network(error.code)
        } catch {
            throw .network(.unknown)
        }
        guard let http = response as? HTTPURLResponse else { throw .unexpectedResponse(status: 0) }
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return APIResponse(
            status: http.statusCode,
            json: object.compactMapValues(Self.sendable),
            retryAfter: Self.retryAfter(http.value(forHTTPHeaderField: "Retry-After"), now: clock.now())
        )
    }

    /// JSON values as Sendable types: strings, numbers, bools, and the `errors` map.
    private static func sendable(_ value: Any) -> (any Sendable)? {
        switch value {
        case let value as String: value
        case let value as NSNumber where CFGetTypeID(value) == CFBooleanGetTypeID(): value.boolValue
        case let value as NSNumber: value.doubleValue == value.doubleValue.rounded() ? value.intValue as any Sendable : value.doubleValue
        case let value as [String: [String]]: value
        case let value as [String: Any]: value.compactMapValues { ($0 as? [String]) } as [String: [String]]
        default: nil
        }
    }

    /// `Retry-After` as seconds from now. Accepts delta-seconds and an HTTP date.
    static func retryAfter(_ header: String?, now: Date) -> TimeInterval? {
        guard let header = header?.trimmingCharacters(in: .whitespaces), !header.isEmpty else { return nil }
        if let seconds = TimeInterval(header) { return seconds.isFinite ? max(seconds, 0) : nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: header).map { max($0.timeIntervalSince(now), 0) }
    }
}

extension Offer {
    init?(_ response: APIResponse) {
        guard let days = response["trial_days"] as? Int else { return nil }
        trialDays = days
        trialRequiresEmail = response["trial_requires_email"] as? Bool ?? false
        refundDays = response["refund_days"] as? Int
        purchaseURL = response.string("purchase_url").flatMap(URL.init(string:))
    }

    /// The offer as it is kept in storage: the same JSON `GET /offer` returns.
    var stored: String {
        var json: [String: Any] = ["trial_days": trialDays, "trial_requires_email": trialRequiresEmail]
        if let refundDays { json["refund_days"] = refundDays }
        if let purchaseURL { json["purchase_url"] = purchaseURL.absoluteString }
        let data = (try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    init?(stored: String) {
        guard let json = (try? JSONSerialization.jsonObject(with: Data(stored.utf8))) as? [String: Any],
              let days = json["trial_days"] as? Int else { return nil }
        self.init(
            trialDays: days,
            trialRequiresEmail: json["trial_requires_email"] as? Bool ?? false,
            refundDays: json["refund_days"] as? Int,
            purchaseURL: (json["purchase_url"] as? String).flatMap(URL.init(string:))
        )
    }
}

extension Renewal {
    init?(_ response: APIResponse) {
        guard let kind = response.string("kind"), let state = response.string("state") else { return nil }
        self.kind = kind
        self.state = state
        endsAt = response.string("ends_at").flatMap(ISO8601.date)
        discountPercent = response["discount_percent"] as? Int
        url = response.string("url").flatMap(URL.init(string:)).flatMap { $0.scheme == "https" ? $0 : nil }
    }
}

extension ServerVerification {
    init?(_ response: APIResponse) {
        guard let valid = response["valid"] as? Bool else { return nil }
        isValid = valid
        kind = response.string("type").flatMap(License.Kind.init(rawValue:))
        expiresAt = response.string("expires_at").flatMap(ISO8601.date)
        reason = valid ? nil : response.reason
    }
}

enum ISO8601 {
    static func date(_ text: String) -> Date? {
        try? Date(text, strategy: .iso8601)
    }
}

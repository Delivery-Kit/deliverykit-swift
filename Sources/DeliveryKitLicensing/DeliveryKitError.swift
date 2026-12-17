import Foundation

/// Why DeliveryKit said no. Sent with a `403` (and a `404` from `/activation/renewal`).
///
/// A struct rather than an enum so a reason added to the API later still comes through.
public struct RejectionReason: RawRepresentable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }

    // Refresh and renewal
    /// The license is not for an active device.
    public static let notActivated = RejectionReason(rawValue: "not_activated")
    /// The seller or the buyer freed this device (or the buyer refunded themselves).
    public static let deactivated = RejectionReason(rawValue: "deactivated")
    /// The subscription's paid time has run out. The license is kept so a renewal can pick up where it left off.
    public static let subscriptionEnded = RejectionReason(rawValue: "subscription_ended")
    /// The order was refunded in Stripe, or the seller revoked its access.
    public static let purchaseNoLongerValid = RejectionReason(rawValue: "purchase_no_longer_valid")
    /// `/activation/renewal`: a one-time purchase, with nothing to renew.
    public static let nothingToRenew = RejectionReason(rawValue: "nothing_to_renew")

    // Trials
    /// The app has no free trial.
    public static let noTrial = RejectionReason(rawValue: "no_trial")
    /// Trials need a verified email first: use ``LicenseManager/requestTrialCode(email:)``.
    public static let emailRequired = RejectionReason(rawValue: "email_required")
    /// This device's (or this email's) trial has run out.
    public static let trialEnded = RejectionReason(rawValue: "trial_ended")
    /// The trial has no recorded start.
    public static let trialUnavailable = RejectionReason(rawValue: "trial_unavailable")
    /// This device's trial was revoked. Still in the server code, though the API reference no longer lists it.
    public static let revoked = RejectionReason(rawValue: "revoked")
    /// The address was given access directly; activate with the email the access was granted to.
    public static let useGrantedAccess = RejectionReason(rawValue: "use_granted_access")
    /// Access the seller granted to that address has ended.
    public static let grantedAccessEnded = RejectionReason(rawValue: "granted_access_ended")

    // `/activation/verify`
    /// Not a license for this app, or not one DeliveryKit knows.
    public static let notALicense = RejectionReason(rawValue: "not_a_license")
    /// The license is past its `exp`.
    public static let expired = RejectionReason(rawValue: "expired")
}

/// Everything the package's calls can fail with.
public enum DeliveryKitError: Error, Equatable, Sendable {
    /// `403`: a definite no from DeliveryKit, with its reason.
    case rejected(RejectionReason)
    /// `422`: the request or code was not accepted. `field` is `code` (wrong or expired code, or no
    /// current access), `device` (the purchase is on as many Macs as allowed, or changed mid-request),
    /// or the request field that failed validation. `message` is written to be shown to the buyer.
    case invalidRequest(field: String, message: String)
    /// `404`: the API is not open for this call right now (activation is off, the seller's account
    /// has lapsed for calls that start something new, or the address is wrong). Not something the buyer can fix.
    case unavailable
    /// `429`: too many requests. Wait at least `retryAfter` seconds.
    case rateLimited(retryAfter: TimeInterval?)
    /// `5xx`: a problem on DeliveryKit's side. Try again later.
    case serverError(status: Int, retryAfter: TimeInterval?)
    /// The request did not reach DeliveryKit (offline, DNS, TLS, timeout).
    case network(URLError.Code)
    /// DeliveryKit answered with something this package does not understand.
    case unexpectedResponse(status: Int)
    /// DeliveryKit returned a license that fails the local check: almost always the wrong public key
    /// or API address in ``LicenseConfiguration``.
    case invalidLicense
    /// The call needs a license and this Mac has none.
    case noLicense
    /// The public key in ``LicenseConfiguration`` is not a base64 Ed25519 key.
    case invalidPublicKey

    /// Whether this failure is temporary: the current license stays and the call can be retried later.
    /// Only ``rejected(_:)`` ever locks the app.
    public var isTransient: Bool {
        switch self {
        case .unavailable, .rateLimited, .serverError, .network, .unexpectedResponse: true
        default: false
        }
    }

    /// The `Retry-After` the server sent, if any.
    public var retryAfter: TimeInterval? {
        switch self {
        case .rateLimited(let seconds), .serverError(_, let seconds): seconds
        default: nil
        }
    }
}

extension DeliveryKitError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .rejected(let reason):
            switch reason {
            case .deactivated: "This Mac was deactivated. Activate again with the email you bought with."
            case .subscriptionEnded: "Your subscription has ended. Renew it to keep using the app."
            case .purchaseNoLongerValid: "This purchase is no longer valid."
            case .trialEnded: "Your free trial has ended."
            case .noTrial, .trialUnavailable, .revoked: "A free trial isn't available for this copy."
            case .emailRequired: "Enter your email to start the free trial."
            case .useGrantedAccess: "Activate with the email your access was granted to."
            case .grantedAccessEnded: "Your granted access has ended. Contact the seller to extend it."
            default: "This license is not valid."
            }
        case .invalidRequest(_, let message): message
        case .unavailable: "Activation isn't available right now. Try again later."
        case .rateLimited: "Too many tries. Wait a minute and try again."
        case .serverError: "DeliveryKit isn't answering right now. Try again later."
        case .network: "Couldn't connect. Check your internet connection and try again."
        case .unexpectedResponse: "Something went wrong. Try again later."
        case .invalidLicense: "The license could not be verified."
        case .noLicense: "This Mac isn't activated."
        case .invalidPublicKey: "The app's license key is not set up correctly."
        }
    }
}

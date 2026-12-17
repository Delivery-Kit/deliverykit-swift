import Foundation

/// What an earlier build of your app kept with its own licensing client, for ``LicenseManager`` to take over.
///
/// Read the values from wherever that build kept them, usually `UserDefaults`, and pass them in
/// ``LicenseConfiguration/legacyLicense`` together with the device ID it used in
/// ``LicenseConfiguration/legacyDeviceID``. The manager imports them when it starts:
///
/// - **Verified.** The license is imported only if its signature is good and it was issued for this app and the
///   legacy device ID, exactly as a license from DeliveryKit is checked.
/// - **Offline.** Nothing is sent to DeliveryKit: no device slot is used, no code is emailed, no license is reissued.
/// - **Idempotent.** The same values are imported once. A license already in storage is replaced only by a newer one
///   (a later `iat`), so if an earlier build is opened again and activates or refreshes, the next launch of this
///   build picks that up.
/// - **Non-destructive.** Nothing is deleted from where the earlier build kept it, so that build keeps working if
///   it is opened again.
///
/// ```swift
/// let defaults = UserDefaults.standard
/// LicenseConfiguration(apiURL: api, publicKey: key,
///     legacyDeviceID: defaults.string(forKey: "DeviceID"),
///     legacyLicense: LegacyLicense(
///         token: defaults.string(forKey: "License"),
///         lockReason: defaults.bool(forKey: "SubscriptionEnded") ? .subscriptionEnded : nil,
///         activatedAt: defaults.object(forKey: "ActivatedAt") as? Date))
/// ```
public struct LegacyLicense: Sendable, Equatable {
    /// The signed license string the earlier build stored, if any.
    public var token: String?
    /// DeliveryKit's last "no" that the earlier build recorded. ``RejectionReason/subscriptionEnded`` applies only
    /// with a purchase license and ``RejectionReason/trialEnded`` only with a trial license, as the manager keeps
    /// them. Any reason with no license, such as ``RejectionReason/notActivated`` for a copy that was refunded or
    /// deactivated, locks the app until it is activated again.
    public var lockReason: RejectionReason?
    /// When this Mac first went from a trial (or nothing) to a purchase license, for re-checks during the refund
    /// period (``RefreshSchedule/refundWindowRefreshAge``).
    public var activatedAt: Date?
    /// The offer DeliveryKit last described, kept as ``LicenseManager/lastOffer`` until ``LicenseManager/offer()``
    /// succeeds.
    public var offer: Offer?

    public init(token: String? = nil, lockReason: RejectionReason? = nil, activatedAt: Date? = nil, offer: Offer? = nil) {
        self.token = token
        self.lockReason = lockReason
        self.activatedAt = activatedAt
        self.offer = offer
    }
}

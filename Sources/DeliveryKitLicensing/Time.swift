import Foundation

/// The source of the current time. ``SystemClock`` in an app; inject your own in tests.
public protocol LicenseClock: Sendable {
    func now() -> Date
}

/// The Mac's own clock.
public struct SystemClock: LicenseClock {
    public init() {}
    public func now() -> Date { Date() }
}

/// "Now" that setting the Mac's clock back does not move.
///
/// The trusted time is the latest of the system clock, the latest time this copy has already
/// seen (kept in storage), and the license's `iat`, which is DeliveryKit's own clock at the
/// moment it signed. Only a fresh license from DeliveryKit moves the floor back, to its `iat`,
/// so a Mac whose clock once ran far ahead is not locked out for good. Deleting the stored
/// floor gains nothing either, because `iat` is inside the signed license.
@MainActor final class TrustedClock {
    let clock: LicenseClock
    let storage: SecureStorage
    private var observed: TimeInterval = 0

    init(clock: LicenseClock, storage: SecureStorage) {
        self.clock = clock
        self.storage = storage
    }
    /// The floor is only rewritten when it moves by more than this, to keep Keychain writes rare.
    var writeGranularity: TimeInterval = 60

    var lastSeen: Date? {
        storage.read(StorageKey.lastSeen).flatMap(TimeInterval.init).map(Date.init(timeIntervalSince1970:))
    }

    func now(issuedAt: Date?) -> Date {
        let floor = Result { try storage.readChecked(StorageKey.lastSeen) }
        let seen = (try? floor.get()).flatMap(TimeInterval.init) ?? 0
        let now = max(clock.now().timeIntervalSince1970, seen, observed, issuedAt?.timeIntervalSince1970 ?? 0)
        observed = now
        if case .success = floor, now > seen + writeGranularity {
            storage.write(String(now), for: StorageKey.lastSeen)
        }
        return Date(timeIntervalSince1970: now)
    }

    /// A license DeliveryKit just issued: its `iat` is the server's clock, so it becomes the floor.
    func reset(to issuedAt: Date) {
        observed = issuedAt.timeIntervalSince1970
        storage.write(String(issuedAt.timeIntervalSince1970), for: StorageKey.lastSeen)
    }
}

/// When to try again after a refresh that did not get an answer.
///
/// No network, a `404`, a `429` or a `5xx` is not an answer: the license keeps working until its own
/// expiry and the app asks again later. The wait starts at ``baseDelay`` and doubles with each failure
/// up to ``maxDelay``, multiplied by a random factor from ``jitter`` so a fleet of copies does not
/// retry in step. A `Retry-After` from the server is honoured as a minimum: the app never asks
/// sooner than the server said.
public struct RetryPolicy: Sendable {
    /// The wait after the first failure. One hour by default.
    public var baseDelay: TimeInterval
    /// The longest wait. One day by default.
    public var maxDelay: TimeInterval
    /// The random factor applied to each wait.
    public var jitter: ClosedRange<Double>
    /// Draws the jitter factor. Replace it in tests for a fixed schedule.
    public var random: @Sendable (ClosedRange<Double>) -> Double

    public init(
        baseDelay: TimeInterval = 3600,
        maxDelay: TimeInterval = 86_400,
        jitter: ClosedRange<Double> = 0.8...1.2,
        random: @escaping @Sendable (ClosedRange<Double>) -> Double = { Double.random(in: $0) }
    ) {
        self.baseDelay = baseDelay
        self.maxDelay = maxDelay
        self.jitter = jitter
        self.random = random
    }

    public static let `default` = RetryPolicy()

    /// The wait after `failures` failures in a row (1 for the first), never longer than ``maxDelay``
    /// and never shorter than `retryAfter`.
    public func delay(afterFailures failures: Int, retryAfter: TimeInterval? = nil) -> TimeInterval {
        let exponent = Double(max(failures, 1) - 1)
        let backoff = min(baseDelay * pow(2, min(exponent, 32)), maxDelay)
        let jittered = min(backoff * random(jitter), maxDelay)
        return max(jittered, retryAfter ?? 0)
    }
}

/// When a license is due for its regular re-check.
public struct RefreshSchedule: Sendable {
    /// Re-check a purchase license once it is this old. 30 days by default; licenses last up to 45.
    public var purchaseRefreshAge: TimeInterval
    /// Re-check sooner when the license is this close to expiring. 7 days by default.
    public var expiryMargin: TimeInterval
    /// Ask about a trial again once its license is this old. 1 day by default.
    public var trialRefreshAge: TimeInterval
    /// While the buyer can still refund themselves, re-check a purchase license once it is this old, so a
    /// refunded copy stops within about a day. 20 hours by default, so an app that checks daily never skips a day.
    /// The refund period is ``Offer/refundDays`` from the last ``LicenseManager/offer()``, counted from activation.
    public var refundWindowRefreshAge: TimeInterval

    public init(
        purchaseRefreshAge: TimeInterval = 30 * 86_400,
        expiryMargin: TimeInterval = 7 * 86_400,
        trialRefreshAge: TimeInterval = 86_400,
        refundWindowRefreshAge: TimeInterval = 20 * 3600
    ) {
        self.purchaseRefreshAge = purchaseRefreshAge
        self.expiryMargin = expiryMargin
        self.trialRefreshAge = trialRefreshAge
        self.refundWindowRefreshAge = refundWindowRefreshAge
    }

    public static let `default` = RefreshSchedule()

    /// - Parameter refundableUntil: When the buyer's refund period ends, if this copy is inside one.
    func isDue(_ license: License, now: Date, refundableUntil: Date? = nil) -> Bool {
        let age = now.timeIntervalSince(license.issuedAt)
        if license.isTrial { return age >= trialRefreshAge }
        if let refundableUntil, now < refundableUntil, age >= refundWindowRefreshAge { return true }
        return age >= purchaseRefreshAge || license.expiresAt.timeIntervalSince(now) < expiryMargin
    }
}

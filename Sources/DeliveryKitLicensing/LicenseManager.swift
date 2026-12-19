import Combine
import Foundation

/// Where this copy stands, from what is stored. Computed with no network call.
public enum LicenseStatus: Sendable, Equatable {
    /// No license on this Mac: offer a trial or activation.
    case unlicensed
    /// Activated against a purchase (or access the seller granted, see ``License/Claims/isTemporary``).
    case licensed(License)
    /// On a free trial until ``License/expiresAt``.
    case trial(License)
    /// The license ran out before it could be refreshed, by the trusted clock. A refresh can still renew
    /// a purchase license; a trial license that ran out means the trial is over.
    case expired(License)
    /// DeliveryKit said no. The license is kept for ``RejectionReason/subscriptionEnded`` (so the buyer
    /// can renew and the same license refreshes again) and ``RejectionReason/trialEnded``; otherwise it is removed.
    case locked(RejectionReason, License?)

    /// Whether the app should be unlocked right now.
    public var isActive: Bool {
        switch self {
        case .licensed, .trial: true
        default: false
        }
    }

    /// The stored license, whatever the status.
    public var license: License? {
        switch self {
        case .unlicensed: nil
        case .licensed(let license), .trial(let license), .expired(let license): license
        case .locked(_, let license): license
        }
    }
}

/// What a refresh did.
public enum RefreshOutcome: Sendable, Equatable {
    /// There is no license to refresh. Start a trial or activate.
    case noLicense
    /// The license is not due for its re-check yet.
    case notDue
    /// No answer this time: the license is kept and the next attempt waits until `until`.
    /// `error` is the failure that caused the wait, or nil when an earlier failure's wait is still running.
    case deferred(until: Date, error: DeliveryKitError?)
    /// DeliveryKit issued a fresh license.
    case refreshed(License)
    /// DeliveryKit said no: the app is locked.
    case locked(RejectionReason)
    /// Activation or deactivation changed the stored license while this refresh was in flight.
    case superseded
}

/// Licensing for a Mac app sold through DeliveryKit.
///
/// Create one at launch, keep it alive for the app's lifetime, and observe ``status`` from SwiftUI.
///
/// ```swift
/// let licensing = try LicenseManager(configuration: .init(
///     apiURL: URL(string: "https://deliverykit.app/api/apps/your-studio/01m7f3…")!,
///     publicKey: "q2X8…hQ="
/// ))
/// licensing.startAutomaticRefresh()   // checks now, then about daily
/// ```
///
/// Only an explicit `403` from DeliveryKit locks the app. Being offline, a `404`, a `429` or a `5xx`
/// keeps the current license working until its own expiry, and the refresh is retried with
/// exponential backoff (see ``RetryPolicy``).
@MainActor
public final class LicenseManager: ObservableObject {
    /// Where this copy stands. Updated after every call and by ``evaluate()``.
    @Published public private(set) var status: LicenseStatus = .unlicensed

    public let configuration: LicenseConfiguration
    /// The stable ID DeliveryKit knows this Mac by. See ``DeviceIdentity``.
    public private(set) var deviceID: String
    /// False while the last evaluation had to rely on a read-only snapshot.
    public private(set) var storageAvailable = false
    private var initialReadPending = true

    private let verifier: LicenseVerifier
    private let storage: SecureStorage
    private let trustedClock: TrustedClock
    private let api: APIClient
    private var inFlightRefresh: Task<RefreshOutcome, Never>?
    private var automaticRefresh: Task<Void, Never>?
    private var licenseRevision: UInt64 = 0

    /// - Parameters:
    ///   - configuration: Your app's API address and public key, and optional settings.
    ///   - storage: Where the license is kept. The Keychain by default; pass ``InMemoryStorage`` in previews.
    ///   - clock: The source of the current time. The system clock by default.
    /// - Throws: ``DeliveryKitError/invalidPublicKey`` if the public key is not a base64 Ed25519 key.
    public convenience init(configuration: LicenseConfiguration, storage: SecureStorage? = nil, clock: LicenseClock = SystemClock()) throws(DeliveryKitError) {
        try self.init(configuration: configuration, storage: storage, clock: clock, hardwareUUID: DeviceIdentity.hardwareUUID)
    }

    init(configuration: LicenseConfiguration, storage: SecureStorage?, clock: LicenseClock, hardwareUUID: () -> String?) throws(DeliveryKitError) {
        let storage = storage ?? KeychainStorage(service: configuration.keychainService)
        do {
            verifier = try LicenseVerifier(publicKey: configuration.publicKey)
        } catch {
            throw .invalidPublicKey
        }
        self.configuration = configuration
        self.storage = storage
        trustedClock = TrustedClock(clock: clock, storage: storage)
        api = APIClient(baseURL: configuration.apiURL, session: configuration.session, buildVersion: configuration.buildVersion, clock: clock)
        deviceID = DeviceIdentity.resolve(
            appID: configuration.appID,
            storage: storage,
            legacyDeviceID: configuration.legacyDeviceID,
            hardwareUUID: hardwareUUID
        )
        evaluate()
    }

    // MARK: - Offline

    /// The stored license if its signature is good and it is for this app and this Mac, expired or not.
    public var license: License? {
        storage.read(StorageKey.license).flatMap { verifier.verify($0, appID: configuration.appID, deviceID: deviceID) }
    }

    /// "Now", as far as licensing is concerned: never earlier than a time this copy has already seen
    /// or the license's issue time, so setting the clock back gains nothing.
    public var trustedNow: Date {
        trustedClock.now(issuedAt: (storageAvailable ? license : status.license)?.issuedAt)
    }

    /// The offer DeliveryKit last described in ``offer()``, kept so the app can word its screens offline.
    /// Nil until it has answered once.
    public var lastOffer: Offer? {
        storage.read(StorageKey.offer).flatMap(Offer.init(stored:))
    }

    /// When this Mac first went from a trial (or nothing) to a purchase license.
    public var activatedAt: Date? {
        storage.read(StorageKey.activatedAt).flatMap(TimeInterval.init).map(Date.init(timeIntervalSince1970:))
    }

    /// The end of the buyer's refund period, counted from ``activatedAt`` with a day's margin, if the seller set one.
    var refundableUntil: Date? {
        guard let days = lastOffer?.refundDays, let activatedAt else { return nil }
        return activatedAt.addingTimeInterval(Double(days + 1) * 86_400)
    }

    /// Recomputes ``status`` from storage with no network call, and returns it.
    @discardableResult
    public func evaluate() -> LicenseStatus {
        var license: License?
        var lock: RejectionReason?
        do {
            if initialReadPending {
                if let saved = try storage.readChecked(StorageKey.deviceID), !saved.isEmpty {
                    deviceID = saved
                } else {
                    storage.write(deviceID, for: StorageKey.deviceID)
                }
                if let legacy = configuration.legacyLicense { try importLegacy(legacy) }
            }
            license = try storage.readChecked(StorageKey.license).flatMap {
                verifier.verify($0, appID: configuration.appID, deviceID: deviceID)
            }
            lock = try storage.readChecked(StorageKey.lockReason).map(RejectionReason.init(rawValue:))
            initialReadPending = false
            storageAvailable = true
        } catch {
            storageAvailable = false
            if initialReadPending, let legacy = configuration.legacyLicense {
                license = legacy.token.flatMap { verifier.verify($0, appID: configuration.appID, deviceID: deviceID) }
                lock = legacy.lockReason
            } else {
                license = status.license
                if case .locked(let reason, _) = status { lock = reason }
            }
            // Keychain access can fail for one item only. A readable rejection or a
            // confirmed deletion must still take precedence over a stale snapshot.
            if let reason = storage.read(StorageKey.lockReason) {
                lock = RejectionReason(rawValue: reason)
            }
            if let lock, lock != .subscriptionEnded && lock != .trialEnded {
                license = nil
            } else if case .success(let token) = Result(catching: { try storage.readChecked(StorageKey.license) }) {
                license = token.flatMap { verifier.verify($0, appID: configuration.appID, deviceID: deviceID) }
            }
        }
        let next: LicenseStatus
        if let lock {
            next = .locked(lock, license)
        } else if let license {
            if license.expiresAt <= trustedClock.now(issuedAt: license.issuedAt) {
                next = .expired(license)
            } else {
                next = license.isTrial ? .trial(license) : .licensed(license)
            }
        } else {
            next = .unlicensed
        }
        if status != next { status = next }
        return next
    }

    // MARK: - Activation

    /// Asks DeliveryKit to email a six-digit code to the address the buyer paid with.
    ///
    /// DeliveryKit answers the same whether or not the address bought the app, so show
    /// "Check your email" either way.
    public func requestActivationCode(email: String) async throws(DeliveryKitError) {
        try await expectAccepted(api.post("activation/request", ["email": email]))
    }

    /// Trades the emailed code for a license on this Mac.
    ///
    /// A ``DeliveryKitError/invalidRequest(field:message:)`` carries a message to show the buyer:
    /// a wrong or expired code, no current access, or a purchase already on as many Macs as allowed.
    @discardableResult
    public func activate(email: String, code: String) async throws(DeliveryKitError) -> License {
        var body = ["email": email, "code": code.trimmingCharacters(in: .whitespacesAndNewlines), "device_id": deviceID]
        if let name = configuration.deviceName { body["device_name"] = name }
        return try accept(await api.post("activation", body, sendsBuildVersion: true))
    }

    /// Frees this Mac so the purchase can be activated on another. The license is forgotten only after
    /// DeliveryKit confirms, or the device slot would stay taken. Afterwards ``status`` is `.locked(.deactivated, nil)`,
    /// as when DeliveryKit reports the deactivation, until the buyer activates again. The device ID is kept: it belongs to the Mac.
    public func deactivate() async throws(DeliveryKitError) {
        guard let deactivated = license else { throw .noLicense }
        let response = try await api.post("activation/deactivate", ["license": deactivated.token])
        guard response.status == 200 else { throw response.error }
        // A refresh can change the token while retaining its activation. A different activation
        // started while this request was pending belongs to the buyer and must not be removed.
        guard license?.claims.activationID == deactivated.claims.activationID else { return }
        licenseRevision &+= 1
        storage.delete(StorageKey.license)
        // The same state DeliveryKit's own `deactivated` answer leaves: not a fresh copy, so no new trial screens.
        storage.write(RejectionReason.deactivated.rawValue, for: StorageKey.lockReason)
        clearBackoff()
        evaluate()
    }

    // MARK: - Trials

    /// Starts this Mac's free trial, or continues the one it already started. Asking again never extends it,
    /// so it is safe to call at every launch.
    ///
    /// Throws ``DeliveryKitError/rejected(_:)`` with ``RejectionReason/emailRequired`` when trials need a
    /// verified email (use ``requestTrialCode(email:)``), and ``RejectionReason/trialEnded`` when the
    /// trial is over, which also locks the app. A Mac that already holds a purchase license gets that
    /// back with no network call, even if it needs a refresh or renewal. Check ``status`` for access.
    @discardableResult
    public func startTrial() async throws(DeliveryKitError) -> License {
        evaluate()
        if let license, !license.isTrial { return license }
        return try accept(await trialResponse())
    }

    /// For trials that need a verified email: emails a code to the address.
    public func requestTrialCode(email: String) async throws(DeliveryKitError) {
        try await expectAccepted(api.post("trial/request", ["email": email, "device_id": deviceID]))
    }

    /// Verifies the trial code and starts the trial.
    ///
    /// If the address already bought the app, DeliveryKit activates the purchase instead: check
    /// ``License/kind`` on the result rather than assuming a trial.
    @discardableResult
    public func activateTrial(email: String, code: String) async throws(DeliveryKitError) -> License {
        var body = ["email": email, "code": code.trimmingCharacters(in: .whitespacesAndNewlines), "device_id": deviceID]
        if let name = configuration.deviceName { body["device_name"] = name }
        return try accept(await api.post("trial/activate", body, sendsBuildVersion: true))
    }

    /// What the seller offers right now: trial length, refund period, where to buy.
    public func offer() async throws(DeliveryKitError) -> Offer {
        let response = try await api.get("offer")
        guard response.status == 200 else { throw response.error }
        guard let offer = Offer(response) else { throw .unexpectedResponse(status: response.status) }
        storage.write(offer.stored, for: StorageKey.offer)
        return offer
    }

    // MARK: - Re-checks

    /// Refreshes the license if it is due, honouring any backoff from earlier failures.
    ///
    /// A purchase license is due once it is 30 days old or within 7 days of expiring; a trial is asked about
    /// again daily. Only a `403` locks the app. Anything else keeps the current license until its own expiry
    /// and schedules the next attempt with exponential backoff and jitter, never sooner than `Retry-After`.
    ///
    /// - Parameter force: Refresh now, due or not and ignoring backoff. For a buyer who has just renewed.
    @discardableResult
    public func refreshIfDue(force: Bool = false) async -> RefreshOutcome {
        if let inFlightRefresh { return await inFlightRefresh.value }
        let task = Task { await self.performRefresh(force: force) }
        inFlightRefresh = task
        let outcome = await task.value
        inFlightRefresh = nil
        return outcome
    }

    /// The time the next refresh attempt waits for after a failure, if one is pending.
    public var nextRefreshAttempt: Date? {
        storage.read(StorageKey.refreshNotBefore).flatMap(TimeInterval.init).map(Date.init(timeIntervalSince1970:))
    }

    /// Calls ``refreshIfDue(force:)`` now and then about every `interval` while the app runs, sooner when
    /// a backoff ends first. Also re-evaluates ``status`` each time, so a license that runs out flips it.
    public func startAutomaticRefresh(every interval: TimeInterval = 86_400) {
        let interval = interval.isFinite ? min(max(interval, 60), 365 * 86_400) : 86_400
        automaticRefresh?.cancel()
        automaticRefresh = Task { [weak self] in
            while !Task.isCancelled {
                guard let wait = await self?.automaticRefreshStep(interval: interval) else { return }
                try? await Task.sleep(for: .seconds(wait))
            }
        }
    }

    /// Stops ``startAutomaticRefresh(every:)``.
    public func stopAutomaticRefresh() {
        automaticRefresh?.cancel()
        automaticRefresh = nil
    }

    func automaticRefreshStep(interval: TimeInterval) async -> TimeInterval {
        let outcome = await refreshIfDue()
        let now = trustedNow
        var wait = interval
        if case .deferred(let until, _) = outcome {
            wait = min(wait, until.timeIntervalSince(now))
        }
        if let license = status.license, status.isActive {
            // Offline or throttled? Still update local access at expiry, before a later retry.
            wait = min(wait, license.expiresAt.timeIntervalSince(now))
        }
        return max(wait, 1)
    }

    /// Asks DeliveryKit whether the stored license still stands. Changes nothing, here or on the server.
    /// Mostly for your own services; the app itself relies on ``refreshIfDue(force:)``.
    public func verifyWithServer() async throws(DeliveryKitError) -> ServerVerification {
        guard let token = storage.read(StorageKey.license) else { throw .noLicense }
        let response = try await api.post("activation/verify", ["license": token])
        guard response.status == 200 else { throw response.error }
        guard let verification = ServerVerification(response) else { throw .unexpectedResponse(status: response.status) }
        return verification
    }

    /// For an app sold by the year or as a subscription: when the paid time ends, and a link the buyer can
    /// open to renew with nothing to type. Nil for a one-time purchase, which has nothing to renew.
    public func renewal() async throws(DeliveryKitError) -> Renewal? {
        guard let token = storage.read(StorageKey.license) else { throw .noLicense }
        let response = try await api.post("activation/renewal", ["license": token])
        if response.status == 404, response.reason == .nothingToRenew { return nil }
        guard response.status == 200 else { throw response.error }
        guard let renewal = Renewal(response) else { throw .unexpectedResponse(status: response.status) }
        return renewal
    }

    // MARK: - Internals

    private func performRefresh(force: Bool) async -> RefreshOutcome {
        defer { evaluate() }
        guard let license else {
            return storage.read(StorageKey.lockReason).map { .locked(RejectionReason(rawValue: $0)) } ?? .noLicense
        }
        let now = trustedClock.now(issuedAt: license.issuedAt)
        let lock = storage.read(StorageKey.lockReason).map(RejectionReason.init(rawValue:))
        if !force {
            // A finished trial stays finished; only a subscription that ended is worth asking about again.
            if let lock, lock != .subscriptionEnded { return .locked(lock) }
            if let notBefore = nextRefreshAttempt, now < notBefore { return .deferred(until: notBefore, error: nil) }
            if lock == nil, !configuration.refreshSchedule.isDue(license, now: now, refundableUntil: refundableUntil) { return .notDue }
        }

        let revision = licenseRevision
        let response: APIResponse
        do {
            response = license.isTrial
                ? try await trialResponse()
                : try await api.post("activation/refresh", ["license": license.token], sendsBuildVersion: true)
        } catch {
            guard licenseRevision == revision else { return .superseded }
            return deferRefresh(after: error)
        }
        guard licenseRevision == revision else { return .superseded }
        do {
            return .refreshed(try accept(response))
        } catch {
            if case .rejected(let reason) = error, case .locked(let storedReason, _) = status, reason == storedReason {
                return .locked(reason)
            }
            return deferRefresh(after: error)
        }
    }

    private func deferRefresh(after error: DeliveryKitError) -> RefreshOutcome {
        let failures = (storage.read(StorageKey.refreshFailures).flatMap(Int.init) ?? 0) + 1
        let delay = configuration.retryPolicy.delay(afterFailures: failures, retryAfter: error.retryAfter)
        let until = trustedNow.addingTimeInterval(delay)
        storage.write(String(failures), for: StorageKey.refreshFailures)
        storage.write(String(until.timeIntervalSince1970), for: StorageKey.refreshNotBefore)
        return .deferred(until: until, error: error)
    }

    private func trialResponse() async throws(DeliveryKitError) -> APIResponse {
        var body = ["device_id": deviceID]
        if let name = configuration.deviceName { body["device_name"] = name }
        return try await api.post("trial", body, sendsBuildVersion: true)
    }

    /// Stores a license DeliveryKit just issued, or applies its `403`.
    private func accept(_ response: APIResponse) throws(DeliveryKitError) -> License {
        guard response.status == 200 else {
            if response.status == 403, let reason = response.reason { lock(reason) }
            throw response.error
        }
        guard let token = response.string("license"),
              let fresh = verifier.verify(token, appID: configuration.appID, deviceID: deviceID)
        else { throw .invalidLicense }
        // A trial response must not discard a renewable purchase or a purchase just activated.
        if fresh.isTrial, let current = license, !current.isTrial { return current }
        if !fresh.isTrial, license?.isTrial ?? true {
            storage.write(String(trustedNow.timeIntervalSince1970), for: StorageKey.activatedAt)
        }
        licenseRevision &+= 1
        storage.write(token, for: StorageKey.license)
        storage.delete(StorageKey.lockReason)
        // iat is DeliveryKit's clock: it becomes the floor, so a clock that once ran ahead is forgiven.
        trustedClock.reset(to: fresh.issuedAt)
        clearBackoff()
        evaluate()
        return fresh
    }

    /// Applies DeliveryKit's "no". Reasons that are answers about a code or an email the buyer just typed
    /// change nothing stored; reasons about this copy's license lock it.
    private func lock(_ reason: RejectionReason) {
        let stored = license
        switch reason {
        case .subscriptionEnded:
            licenseRevision &+= 1
            // Kept: renewal takes it, and after a renewal the same license refreshes again.
            storage.write(reason.rawValue, for: StorageKey.lockReason)
            // Ask again in a day rather than at every launch.
            storage.write(String(trustedNow.addingTimeInterval(configuration.retryPolicy.maxDelay).timeIntervalSince1970), for: StorageKey.refreshNotBefore)
            storage.delete(StorageKey.refreshFailures)
        case .trialEnded where stored == nil || stored?.isTrial == true:
            licenseRevision &+= 1
            // Kept: an expired trial can still install a recovery build with it.
            storage.write(reason.rawValue, for: StorageKey.lockReason)
            clearBackoff()
        case .revoked where stored == nil || stored?.isTrial == true:
            licenseRevision &+= 1
            storage.delete(StorageKey.license)
            storage.write(reason.rawValue, for: StorageKey.lockReason)
            clearBackoff()
        case .notActivated, .deactivated, .purchaseNoLongerValid:
            guard stored != nil else { break }
            licenseRevision &+= 1
            // Refunded, revoked or deactivated: the license no longer stands.
            storage.delete(StorageKey.license)
            storage.write(reason.rawValue, for: StorageKey.lockReason)
            clearBackoff()
        default:
            // email_required, no_trial, use_granted_access, … : nothing about the stored license changed.
            break
        }
        evaluate()
    }

    /// Takes over what an earlier build stored. See ``LegacyLicense`` for the rules: verified, offline,
    /// once per distinct set of values, and never replacing a newer license.
    private func importLegacy(_ legacy: LegacyLicense) throws {
        let fingerprint = DeviceIdentity.sha256Hex([
            legacy.token ?? "", legacy.lockReason?.rawValue ?? "",
            legacy.activatedAt.map { String($0.timeIntervalSince1970) } ?? "", legacy.offer?.stored ?? "",
        ].joined(separator: "\n"))
        let current = try storage.readChecked(StorageKey.license).flatMap {
            verifier.verify($0, appID: configuration.appID, deviceID: deviceID)
        }
        let existingLock = try storage.readChecked(StorageKey.lockReason)
        guard try storage.readChecked(StorageKey.legacyImported) != fingerprint else { return }
        if let offer = legacy.offer, storage.read(StorageKey.offer) == nil {
            storage.write(offer.stored, for: StorageKey.offer)
        }
        if let activatedAt = legacy.activatedAt, storage.read(StorageKey.activatedAt) == nil {
            storage.write(String(activatedAt.timeIntervalSince1970), for: StorageKey.activatedAt)
        }
        if let imported = legacy.token.flatMap({ verifier.verify($0, appID: configuration.appID, deviceID: deviceID) }) {
            // The same license or a newer one: the earlier build's view of it is the latest.
            if current == nil || imported.issuedAt >= current!.issuedAt {
                if imported.token != current?.token {
                    storage.write(imported.token, for: StorageKey.license)
                    clearBackoff()
                }
                // Only the reasons the manager itself keeps alongside a license of that kind.
                let kept = imported.isTrial ? RejectionReason.trialEnded : .subscriptionEnded
                if legacy.lockReason == kept {
                    storage.write(kept.rawValue, for: StorageKey.lockReason)
                } else {
                    storage.delete(StorageKey.lockReason)
                }
            }
        } else if legacy.token == nil, let reason = legacy.lockReason,
                  [.notActivated, .deactivated, .purchaseNoLongerValid].contains(reason) {
            storage.delete(StorageKey.license)
            clearBackoff()
            storage.write(reason.rawValue, for: StorageKey.lockReason)
        } else if current == nil, let reason = legacy.lockReason, existingLock == nil {
            // Refunded, deactivated or trial over with no license kept: still locked.
            storage.write(reason.rawValue, for: StorageKey.lockReason)
        }
        storage.write(fingerprint, for: StorageKey.legacyImported)
    }

    private func clearBackoff() {
        storage.delete(StorageKey.refreshFailures)
        storage.delete(StorageKey.refreshNotBefore)
    }

    private func expectAccepted(_ response: APIResponse) throws(DeliveryKitError) {
        guard (200..<300).contains(response.status) else { throw response.error }
    }
}

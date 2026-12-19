import Foundation
import Testing
@testable import DeliveryKitLicensing

@Suite("Importing an earlier build's license")
@MainActor
struct LegacyImportTests {
    let day = Fixture.day
    let key = TestSigner()
    let offer = Offer(trialDays: 14, trialRequiresEmail: true, refundDays: 14, purchaseURL: URL(string: "https://deliverykit.app/w/s/products/kite"))

    func token(typ: String = "license", deviceID: String = Fixture.deviceID, issued: TimeInterval = -Fixture.day, days: Double = 45) -> String {
        let iat = Fixture.start + issued
        return key.license(typ: typ, deviceID: deviceID, iat: iat, exp: iat + days * day)
    }

    @Test func importsAVerifiedLicenseAndItsStateWithNoNetworkCall() throws {
        let paid = token()
        let activated = Fixture.start - 2 * day
        let h = try Harness(key: key, legacyLicense: LegacyLicense(token: paid, lockReason: .subscriptionEnded, activatedAt: activated, offer: offer))
        guard case .locked(.subscriptionEnded, let kept?) = h.manager.status else { Issue.record("lapsed state lost: \(h.manager.status)"); return }
        #expect(kept.token == paid)
        #expect(h.manager.lastOffer == offer)
        #expect(h.manager.activatedAt == activated)
        #expect(h.storage.read(StorageKey.deviceID) == Fixture.deviceID)
        #expect(h.server.requests.isEmpty)
    }

    @Test func refusesAnotherMacsLicense() throws {
        let h = try Harness(key: key, legacyLicense: LegacyLicense(token: token(deviceID: "another-mac-0001")))
        #expect(h.manager.status == .unlicensed)
        #expect(h.storage.read(StorageKey.license) == nil)
    }

    @Test func aTrialEndingIsOnlyKeptWithATrialLicense() throws {
        // A purchase license cannot be "trial ended": the earlier build's flag is stale, so the purchase stands.
        let h = try Harness(key: key, legacyLicense: LegacyLicense(token: token(), lockReason: .trialEnded))
        guard case .licensed = h.manager.status else { Issue.record("expected licensed, got \(h.manager.status)"); return }
        let t = try Harness(key: key, legacyLicense: LegacyLicense(token: token(typ: "trial", days: 0.5), lockReason: .trialEnded))
        guard case .locked(.trialEnded, _?) = t.manager.status else { Issue.record("expected trial ended, got \(t.manager.status)"); return }
    }

    @Test func anEndingWithNoLicenseStaysLocked() throws {
        let h = try Harness(key: key, legacyLicense: LegacyLicense(lockReason: .notActivated))
        #expect(h.manager.status == .locked(.notActivated, nil))
    }

    @Test func importsOnceAndNeverReplacesANewerLicense() throws {
        let storage = InMemoryStorage([StorageKey.deviceID: Fixture.deviceID])
        let clock = TestClock(Fixture.start)
        let old = LegacyLicense(token: token(issued: -10 * day))
        _ = try Harness(storage: storage, clock: clock, key: key, legacyLicense: old)
        #expect(storage.read(StorageKey.license) == old.token)

        // This build refreshed since; the earlier build's values are unchanged.
        let refreshed = token(issued: 0)
        storage.write(refreshed, for: StorageKey.license)
        _ = try Harness(storage: storage, clock: clock, key: key, legacyLicense: old)
        #expect(storage.read(StorageKey.license) == refreshed)

        // The earlier build was opened again and stored something, but older than what this build has.
        let older = LegacyLicense(token: token(issued: -5 * day))
        _ = try Harness(storage: storage, clock: clock, key: key, legacyLicense: older)
        #expect(storage.read(StorageKey.license) == refreshed)

        // The earlier build activated again after this one last ran: the newer license is picked up.
        let newer = LegacyLicense(token: token(issued: 0.5 * day))
        _ = try Harness(storage: storage, clock: clock, key: key, legacyLicense: newer)
        #expect(storage.read(StorageKey.license) == newer.token)
    }

    @Test func rollbackTerminationClearsThePurchaseAndBackoffAcrossRestarts() throws {
        for reason in [RejectionReason.deactivated, .notActivated, .purchaseNoLongerValid] {
            let h = try Harness(key: key, legacyLicense: LegacyLicense(token: token()))
            h.storage.write("2", for: StorageKey.refreshFailures)
            h.storage.write("123", for: StorageKey.refreshNotBefore)
            for _ in 0..<2 {
                let restarted = try Harness(storage: h.storage, key: key, legacyLicense: LegacyLicense(lockReason: reason))
                #expect(restarted.manager.status == .locked(reason, nil))
                #expect(restarted.manager.nextRefreshAttempt == nil)
                #expect(h.storage.read(StorageKey.refreshFailures) == nil)
                #expect(h.storage.read(StorageKey.license) == nil)
            }
        }
    }

    @Test func deniedReadsUseOnlyVerifiedSnapshotsUntilStorageReturns() throws {
        struct Storage: SecureStorage {
            let items = InMemoryStorage(["denied": "yes"])
            func readChecked(_ account: String) throws -> String? {
                if let denied = items.read("denied"), denied == "yes" || denied == account { throw DeliveryKitError.unavailable }
                return items.read(account)
            }
            func read(_ account: String) -> String? { try? readChecked(account) }
            func write(_ value: String, for account: String) { items.write(value, for: account) }
            func delete(_ account: String) { items.delete(account) }
        }
        let storage = Storage()
        let clock = TestClock(Fixture.start)
        func launch(_ legacy: LegacyLicense) throws -> LicenseManager {
            try LicenseManager(configuration: LicenseConfiguration(apiURL: Fixture.apiURL, publicKey: key.publicKeyBase64,
                legacyDeviceID: Fixture.deviceID, legacyLicense: legacy), storage: storage, clock: clock)
        }
        let paid = LegacyLicense(token: token())
        #expect(try launch(LegacyLicense(token: token(deviceID: "another-mac"))).status == .unlicensed)
        #expect(try !launch(LegacyLicense(token: token(), lockReason: .subscriptionEnded)).status.isActive)
        let manager = try launch(paid)
        #expect(manager.status.isActive && !manager.storageAvailable)
        #expect(storage.items.read(StorageKey.deviceID) == nil)
        #expect(storage.items.read(StorageKey.legacyImported) == nil)
        storage.delete("denied")
        #expect(manager.evaluate().isActive && manager.storageAvailable)
        #expect(storage.read(StorageKey.license) == paid.token)
        storage.write("yes", for: "denied")
        clock.advance(50 * day)
        #expect(!manager.evaluate().isActive)
        clock.set(Fixture.start)
        #expect(!manager.evaluate().isActive)
        storage.delete("denied")
        storage.delete(StorageKey.license)
        #expect(manager.evaluate() == .unlicensed)
        storage.write("yes", for: "denied")
        #expect(manager.evaluate() == .unlicensed)
        storage.write(StorageKey.lockReason, for: "denied")
        #expect(try launch(paid).status == .unlicensed)
        storage.write(StorageKey.license, for: "denied")
        storage.write(RejectionReason.deactivated.rawValue, for: StorageKey.lockReason)
        #expect(try launch(paid).status == .locked(.deactivated, nil))
    }

    @Test func rechecksDailyDuringTheRefundPeriod() async throws {
        let h = try Harness(key: key, legacyLicense: LegacyLicense(token: token(issued: 0), activatedAt: Fixture.start, offer: offer))
        let fresh = h.licenseJSON(days: 45)
        h.server.respond { _ in .ok(fresh) }
        h.clock.advance(19 * 3600)
        #expect(await h.manager.refreshIfDue() == .notDue)
        h.clock.advance(2 * 3600)
        guard case .refreshed = await h.manager.refreshIfDue() else { Issue.record("expected a refund-period re-check"); return }
        // A re-check does not move the activation date.
        #expect(h.manager.activatedAt == Fixture.start)

        // After the refund period, back to monthly.
        h.clock.advance(16 * day)
        #expect(await h.manager.refreshIfDue() == .notDue)
    }

    @Test func noRefundPeriodMeansMonthly() async throws {
        let h = try Harness(key: key, legacyLicense: LegacyLicense(token: token(issued: 0), activatedAt: Fixture.start))
        h.clock.advance(2 * day)
        #expect(await h.manager.refreshIfDue() == .notDue)
        #expect(h.server.requests.isEmpty)
    }

    @Test func activatingRecordsTheDateAndTheOfferIsKept() async throws {
        let h = try Harness(key: key)
        let paid = h.licenseJSON()
        h.server.respond { request in
            request.path == "offer"
                ? .ok(#"{"trial_requires_email":true,"trial_days":14,"refund_days":14,"purchase_url":"https://deliverykit.app/w/s/products/kite"}"#)
                : .ok(paid)
        }
        #expect(try await h.manager.offer() == offer)
        #expect(h.manager.lastOffer == offer)
        #expect(h.manager.activatedAt == nil)
        try await h.manager.activate(email: "ada@example.com", code: "123456")
        #expect(h.manager.activatedAt == Fixture.start)
    }
}

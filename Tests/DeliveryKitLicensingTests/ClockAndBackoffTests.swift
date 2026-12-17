import Foundation
import Testing
@testable import DeliveryKitLicensing

@Suite("Clock rollback")
@MainActor
struct ClockRollbackTests {
    let day = Fixture.day

    @Test func aLicenseIsValidUntilItsExpiry() throws {
        let h = try Harness()
        h.install(days: 45)
        #expect(h.manager.status.isActive)
        h.clock.advance(44 * day)
        #expect(h.manager.evaluate().isActive)
        h.clock.advance(2 * day)
        guard case .expired = h.manager.evaluate() else { Issue.record("expected expired"); return }
    }

    @Test func settingTheClockBackDoesNotRevive() throws {
        let h = try Harness()
        h.install(days: 45)
        h.clock.advance(50 * day)
        guard case .expired = h.manager.evaluate() else { Issue.record("expected expired"); return }
        // Back to a time the license covered: the stored last-seen time holds "now" where it was.
        h.clock.advance(-40 * day)
        guard case .expired = h.manager.evaluate() else { Issue.record("rollback revived the license"); return }
        #expect(h.manager.trustedNow == Fixture.start + 50 * day)
    }

    @Test func deletingTheFloorStillLeavesTheLicensesIssueTime() throws {
        let h = try Harness()
        // Issued 40 days from "now": the clock was set back before the app ever saw it.
        h.install(days: 45, issued: Fixture.start + 40 * day)
        h.storage.delete(StorageKey.lastSeen)
        #expect(h.manager.trustedNow == Fixture.start + 40 * day)
        h.clock.set(Fixture.start - 365 * day)
        #expect(h.manager.trustedNow == Fixture.start + 40 * day)
    }

    @Test func aFreshLicenseResetsTheFloor() async throws {
        let h = try Harness()
        h.install(days: 45)
        // The Mac's clock once ran a year ahead and the app saw it.
        h.clock.advance(365 * day)
        _ = h.manager.evaluate()
        // The clock is corrected; the floor still says a year ahead, so the license looks expired.
        h.clock.set(Fixture.start + 31 * day)
        guard case .expired = h.manager.evaluate() else { Issue.record("expected expired"); return }

        // DeliveryKit issues a fresh license with its own clock's iat: that becomes the floor.
        let fresh = h.licenseJSON(days: 45, issued: Fixture.start + 31 * day)
        h.server.respond { _ in .ok(fresh) }
        let outcome = await h.manager.refreshIfDue()
        guard case .refreshed = outcome else { Issue.record("expected refreshed, got \(outcome)"); return }
        #expect(h.manager.trustedNow == Fixture.start + 31 * day)
        #expect(h.manager.status.isActive)
    }

    @Test func theFloorOnlyMovesForward() {
        let storage = InMemoryStorage()
        let clock = TestClock(Fixture.start)
        let trusted = TrustedClock(clock: clock, storage: storage)
        #expect(trusted.now(issuedAt: nil) == Fixture.start)
        clock.advance(3600)
        #expect(trusted.now(issuedAt: nil) == Fixture.start + 3600)
        clock.advance(-7200)
        #expect(trusted.now(issuedAt: nil) == Fixture.start + 3600)
        #expect(trusted.now(issuedAt: Fixture.start + 7200) == Fixture.start + 7200)
    }
}

@Suite("Retry policy")
struct RetryPolicyTests {
    @Test func doublesFromAnHourUpToADay() {
        let policy = RetryPolicy(random: { _ in 1.0 })
        let delays = (1...8).map { policy.delay(afterFailures: $0) }
        #expect(delays == [3600, 7200, 14_400, 28_800, 57_600, 86_400, 86_400, 86_400])
        #expect(policy.delay(afterFailures: 10_000) == 86_400)
    }

    @Test func appliesJitterWithinTheRangeAndUnderTheCap() {
        let low = RetryPolicy(random: { $0.lowerBound })
        let high = RetryPolicy(random: { $0.upperBound })
        #expect(low.delay(afterFailures: 1) == 3600 * 0.8)
        #expect(high.delay(afterFailures: 1) == 3600 * 1.2)
        #expect(high.delay(afterFailures: 6) == 86_400)
        let real = RetryPolicy()
        for _ in 0..<100 {
            #expect((2880...4320).contains(real.delay(afterFailures: 1)))
        }
    }

    @Test func neverRetriesSoonerThanRetryAfter() {
        let policy = RetryPolicy(random: { _ in 1.0 })
        #expect(policy.delay(afterFailures: 1, retryAfter: 30) == 3600)
        #expect(policy.delay(afterFailures: 1, retryAfter: 10_000) == 10_000)
    }

    @Test func parsesRetryAfterSecondsAndDates() {
        let now = Date(timeIntervalSince1970: 1_800_000_000) // Fri, 15 Jan 2027 08:00:00 GMT
        #expect(APIClient.retryAfter("120", now: now) == 120)
        #expect(APIClient.retryAfter(" 7 ", now: now) == 7)
        #expect(APIClient.retryAfter("Fri, 15 Jan 2027 08:02:00 GMT", now: now) == 120)
        #expect(APIClient.retryAfter("Fri, 15 Jan 2027 07:00:00 GMT", now: now) == 0)
        #expect(APIClient.retryAfter("soon", now: now) == nil)
        #expect(APIClient.retryAfter("infinity", now: now) == nil)
        #expect(APIClient.retryAfter("nan", now: now) == nil)
        #expect(APIClient.retryAfter(nil, now: now) == nil)
    }
}

@Suite("Refresh and backoff")
@MainActor
struct RefreshTests {
    let day = Fixture.day

    @Test func doesNothingUntilDue() async throws {
        let h = try Harness()
        h.install(days: 45)
        h.clock.advance(29 * day)
        #expect(await h.manager.refreshIfDue() == .notDue)
        #expect(h.server.requests.isEmpty)
    }

    @Test func isDueAfterThirtyDaysOrNearExpiry() async throws {
        let h = try Harness()
        h.install(days: 10) // a subscription's license ends with its paid time
        h.clock.advance(4 * day)
        let fresh = h.licenseJSON(days: 45)
        h.server.respond { _ in .ok(fresh) }
        guard case .refreshed = await h.manager.refreshIfDue() else { Issue.record("expected refresh"); return }
        let request = try #require(h.server.requests.first)
        #expect(request.path == "activation/refresh")
        #expect(request.body["license"] != nil)
        #expect(request.body["build_version"] == "48")
    }

    @Test func backsOffExponentiallyAndKeepsTheLicense() async throws {
        let h = try Harness()
        h.install(days: 45)
        h.clock.advance(31 * day)
        h.server.respond { _ in .status(503) }

        var expected: [TimeInterval] = [3600, 7200, 14_400, 28_800, 57_600, 86_400, 86_400]
        while !expected.isEmpty {
            let wait = expected.removeFirst()
            let now = h.manager.trustedNow
            let outcome = await h.manager.refreshIfDue()
            #expect(outcome == .deferred(until: now + wait, error: .serverError(status: 503, retryAfter: nil)))
            #expect(h.manager.status.isActive, "a 5xx must not lock the app")
            // Asking again before the wait is over does not touch the network.
            let calls = h.server.requests.count
            h.clock.advance(wait - 1)
            #expect(await h.manager.refreshIfDue() == .deferred(until: now + wait, error: nil))
            #expect(h.server.requests.count == calls)
            h.clock.advance(1)
        }
    }

    @Test(arguments: [404, 429, 500, 502])
    func temporaryFailuresNeverLock(_ status: Int) async throws {
        let h = try Harness()
        h.install(days: 45)
        h.clock.advance(31 * day)
        h.server.respond { _ in .status(status) }
        let outcome = await h.manager.refreshIfDue()
        guard case .deferred(_, let error?) = outcome else { Issue.record("expected deferred, got \(outcome)"); return }
        #expect(error.isTransient)
        #expect(h.manager.status.isActive)
        #expect(h.manager.license != nil)
    }

    @Test func beingOfflineKeepsTheLicenseUntilItExpires() async throws {
        let h = try Harness()
        h.install(days: 45)
        h.clock.advance(31 * day)
        h.server.respond { _ in .offline() }
        let outcome = await h.manager.refreshIfDue()
        #expect(outcome == .deferred(until: Fixture.start + 31 * day + 3600, error: .network(.notConnectedToInternet)))
        #expect(h.manager.status.isActive)
        h.clock.advance(15 * day)
        guard case .expired(let license) = h.manager.evaluate() else { Issue.record("expected expired"); return }
        #expect(license.kind == .purchase)
    }

    @Test func honoursRetryAfterOnA429() async throws {
        let h = try Harness()
        h.install(days: 45)
        h.clock.advance(31 * day)
        h.server.respond { _ in .status(429, headers: ["Retry-After": "18000"]) }
        let outcome = await h.manager.refreshIfDue()
        #expect(outcome == .deferred(until: Fixture.start + 31 * day + 18_000, error: .rateLimited(retryAfter: 18_000)))
    }

    @Test func aSuccessClearsTheBackoff() async throws {
        let h = try Harness()
        h.install(days: 45)
        h.clock.advance(31 * day)
        h.server.respond { _ in .status(500) }
        _ = await h.manager.refreshIfDue()
        h.clock.advance(3600)
        _ = await h.manager.refreshIfDue()
        #expect(h.storage.read(StorageKey.refreshFailures) == "2")

        h.clock.advance(7200)
        let fresh = h.licenseJSON(days: 45)
        h.server.respond { _ in .ok(fresh) }
        guard case .refreshed = await h.manager.refreshIfDue() else { Issue.record("expected refresh"); return }
        #expect(h.storage.read(StorageKey.refreshFailures) == nil)
        #expect(h.manager.nextRefreshAttempt == nil)
    }

    @Test(arguments: ["purchase_no_longer_valid", "deactivated", "not_activated"])
    func a403LocksAndForgetsTheLicense(_ reason: String) async throws {
        let h = try Harness()
        h.install(days: 45)
        h.clock.advance(31 * day)
        h.server.respond { _ in .status(403, #"{"reason":"\#(reason)"}"#) }
        #expect(await h.manager.refreshIfDue() == .locked(RejectionReason(rawValue: reason)))
        #expect(h.manager.status == .locked(RejectionReason(rawValue: reason), nil))
        #expect(h.storage.read(StorageKey.license) == nil)
        // The device ID belongs to the Mac, not the license.
        #expect(h.storage.read(StorageKey.deviceID) == Fixture.deviceID)
        // Locked stays locked across launches.
        #expect(await h.manager.refreshIfDue() == .locked(RejectionReason(rawValue: reason)))
    }

    @Test func anEndedSubscriptionKeepsTheLicenseAndUnlocksAfterRenewal() async throws {
        let h = try Harness()
        h.install(days: 20)
        h.clock.advance(19 * day)
        h.server.respond { _ in .status(403, #"{"reason":"subscription_ended"}"#) }
        #expect(await h.manager.refreshIfDue() == .locked(.subscriptionEnded))
        guard case .locked(.subscriptionEnded, let kept?) = h.manager.status else { Issue.record("license not kept"); return }
        #expect(kept.kind == .purchase)

        // It asks again a day later, not at every launch.
        h.clock.advance(3600)
        guard case .deferred = await h.manager.refreshIfDue() else { Issue.record("expected wait"); return }

        // The buyer renews and says so.
        let fresh = h.licenseJSON(days: 45)
        h.server.respond { _ in .ok(fresh) }
        guard case .refreshed = await h.manager.refreshIfDue(force: true) else { Issue.record("expected refresh"); return }
        guard case .licensed = h.manager.status else { Issue.record("expected licensed"); return }
    }

    @Test func aTrialIsRecheckedThroughTheTrialCall() async throws {
        let h = try Harness()
        h.install(typ: "trial", days: 14)
        h.clock.advance(2 * day)
        let fresh = h.licenseJSON(typ: "trial", days: 12)
        h.server.respond { _ in .ok(fresh) }
        guard case .refreshed(let license) = await h.manager.refreshIfDue() else { Issue.record("expected refresh"); return }
        #expect(license.isTrial)
        #expect(h.server.requests.map(\.path) == ["trial"])
        #expect(h.server.requests.first?.body["device_id"] == Fixture.deviceID)
    }

    @Test func concurrentRefreshesShareOneRequest() async throws {
        let h = try Harness()
        h.install(days: 45)
        h.clock.advance(31 * day)
        let fresh = h.licenseJSON(days: 45)
        h.server.respond { _ in .ok(fresh) }
        async let a = h.manager.refreshIfDue()
        async let b = h.manager.refreshIfDue()
        _ = await (a, b)
        #expect(h.server.requests.count == 1)
    }
}

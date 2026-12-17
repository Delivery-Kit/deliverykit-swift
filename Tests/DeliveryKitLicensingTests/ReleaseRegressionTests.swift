import Foundation
import Testing
@testable import DeliveryKitLicensing

@Suite("Release regressions")
@MainActor
struct ReleaseRegressionTests {
    @Test func anExpiredPurchaseIsNotReplacedByAPromotionalTrial() async throws {
        let h = try Harness()
        h.install(days: 1)
        let purchase = try #require(h.manager.license)
        h.clock.advance(2 * Fixture.day)

        #expect(try await h.manager.startTrial() == purchase)
        #expect(h.server.requests.isEmpty)
        #expect(h.manager.status == .expired(purchase))

        let trial = h.licenseJSON(typ: "trial", days: 14)
        h.server.respond { _ in .ok(trial) }
        #expect(try await h.manager.activateTrial(email: "buyer@example.test", code: "123456") == purchase)
        #expect(h.manager.status == .expired(purchase))
    }

    @Test(.timeLimit(.minutes(1))) func aPendingTrialRefreshDoesNotOverwriteANewPurchase() async throws {
        let h = try Harness()
        h.install(typ: "trial", days: 14)
        let gate = StubReplyGate()
        let trial = h.licenseJSON(typ: "trial", days: 14)
        let paid = h.licenseJSON()
        h.server.respond { request in
            switch request.path {
            case "trial": .init(status: 200, json: trial, gate: gate)
            case "activation": .ok(paid)
            default: .status(500)
            }
        }
        let pending = Task { await h.manager.refreshIfDue(force: true) }
        await gate.waitUntilParked()
        defer { gate.release() }
        let purchase = try await h.manager.activate(email: "buyer@example.test", code: "123456")
        gate.release()
        #expect(await pending.value == .superseded)
        #expect(h.manager.status == .licensed(purchase))
    }

    @Test(.timeLimit(.minutes(1))) func aPendingRefreshDoesNotRestoreADeactivatedPurchase() async throws {
        let h = try Harness()
        h.install()
        let gate = StubReplyGate()
        let paid = h.licenseJSON()
        h.server.respond { request in
            switch request.path {
            case "activation/refresh": .init(status: 200, json: paid, gate: gate)
            case "activation/deactivate": .ok(#"{"status":"deactivated"}"#)
            default: .status(500)
            }
        }
        let pending = Task { await h.manager.refreshIfDue(force: true) }
        await gate.waitUntilParked()
        defer { gate.release() }
        try await h.manager.deactivate()
        gate.release()
        #expect(await pending.value == .superseded)
        #expect(h.manager.status == .locked(.deactivated, nil))
        #expect(h.manager.license == nil)
    }

    @Test func anActiveLicenseExpiresLocallyWhileWaitingToRetry() async throws {
        let h = try Harness()
        let expires = h.clock.now() + 10
        h.install(issued: expires - 45 * Fixture.day)
        h.server.respond { _ in .status(429, "{}", headers: ["Retry-After": "3600"]) }

        #expect(await h.manager.automaticRefreshStep(interval: Fixture.day) == 10)
        #expect(h.manager.status.isActive)

        h.clock.advance(10)
        guard case .deferred(_, nil) = await h.manager.refreshIfDue() else { Issue.record("expected cached Retry-After"); return }
        guard case .expired = h.manager.status else { Issue.record("local state did not expire"); return }
        #expect(h.server.requests.count == 1)
    }

    @Test func aTrialRejectionThatDoesNotRevokeAccessDoesNotReportALock() async throws {
        let h = try Harness()
        h.install(typ: "trial", days: 14)
        let trial = try #require(h.manager.license)
        h.server.respond { _ in .status(403, #"{"reason":"no_trial"}"#) }
        let expected = RefreshOutcome.deferred(until: h.clock.now() + 3600, error: .rejected(.noTrial))

        #expect(await h.manager.refreshIfDue(force: true) == expected)
        #expect(h.manager.status == .trial(trial))
    }
}

import Foundation
import Testing
@testable import DeliveryKitLicensing

@Suite("Activation, trials and other calls")
@MainActor
struct FlowTests {
    @Test func startsUnlicensed() throws {
        let h = try Harness()
        #expect(h.manager.status == .unlicensed)
        #expect(h.manager.deviceID == Fixture.deviceID)
    }

    @Test func requestsACodeThenActivates() async throws {
        let h = try Harness()
        let license = h.licenseJSON()
        h.server.respond { request in
            switch request.path {
            case "activation/request": .status(202, #"{"status":"sent_if_purchased"}"#)
            case "activation": .ok(license)
            default: .status(500)
            }
        }
        try await h.manager.requestActivationCode(email: "ada@example.com")
        let activated = try await h.manager.activate(email: "ada@example.com", code: " 482913 ")
        #expect(activated.kind == .purchase)
        guard case .licensed(let stored) = h.manager.status else { Issue.record("expected licensed"); return }
        #expect(stored == activated)

        let requests = h.server.requests
        #expect(requests.map(\.path) == ["activation/request", "activation"])
        #expect(requests[0].body == ["email": "ada@example.com"])
        #expect(requests[0].headers["Content-Type"] == "application/json")
        #expect(requests[0].headers["Accept"] == "application/json")
        #expect(requests[1].body == [
            "email": "ada@example.com", "code": "482913", "device_id": Fixture.deviceID,
            "device_name": "Test Mac", "build_version": "48",
        ])
    }

    @Test func aWrongCodeIsA422WithAMessageToShow() async throws {
        let h = try Harness()
        h.server.respond { _ in
            .status(422, #"{"message":"That code is not right or has expired. Request a new one.","errors":{"code":["That code is not right or has expired. Request a new one."]}}"#)
        }
        await #expect(throws: DeliveryKitError.invalidRequest(field: "code", message: "That code is not right or has expired. Request a new one.")) {
            try await h.manager.activate(email: "ada@example.com", code: "000000")
        }
        #expect(h.manager.status == .unlicensed)
    }

    @Test func theDeviceLimitIsA422OnDevice() async throws {
        let h = try Harness()
        h.server.respond { _ in
            .status(422, #"{"message":"x","errors":{"device":["This purchase is already active on 2 devices. Deactivate one to use it here."]}}"#)
        }
        do {
            try await h.manager.activate(email: "ada@example.com", code: "123456")
            Issue.record("expected an error")
        } catch {
            #expect(error == .invalidRequest(field: "device", message: "This purchase is already active on 2 devices. Deactivate one to use it here."))
            #expect(error.errorDescription == "This purchase is already active on 2 devices. Deactivate one to use it here.")
        }
    }

    @Test func aLicenseThatFailsTheLocalCheckIsRejected() async throws {
        let h = try Harness()
        let foreign = TestSigner().license(iat: Fixture.start, exp: Fixture.start + 45 * Fixture.day)
        h.server.respond { _ in .ok(#"{"license":"\#(foreign)"}"#) }
        await #expect(throws: DeliveryKitError.invalidLicense) {
            try await h.manager.activate(email: "ada@example.com", code: "123456")
        }
        #expect(h.storage.read(StorageKey.license) == nil)
    }

    @Test func activationThatIsNotOpenIs404() async throws {
        let h = try Harness()
        h.server.respond { _ in .status(404) }
        await #expect(throws: DeliveryKitError.unavailable) { try await h.manager.requestActivationCode(email: "a@b.co") }
    }

    @Test func startsATrial() async throws {
        let h = try Harness()
        let trial = h.licenseJSON(typ: "trial", days: 14)
        h.server.respond { _ in .ok(trial) }
        let license = try await h.manager.startTrial()
        #expect(license.isTrial)
        guard case .trial = h.manager.status else { Issue.record("expected trial"); return }
        #expect(h.server.requests.first?.body == ["device_id": Fixture.deviceID, "device_name": "Test Mac", "build_version": "48"])
    }

    @Test func aTrialThatNeedsAnEmailChangesNothing() async throws {
        let h = try Harness()
        h.server.respond { _ in .status(403, #"{"reason":"email_required"}"#) }
        await #expect(throws: DeliveryKitError.rejected(.emailRequired)) { try await h.manager.startTrial() }
        #expect(h.manager.status == .unlicensed)
    }

    @Test func anEndedTrialLocksAndKeepsTheTrialLicense() async throws {
        let h = try Harness()
        h.install(typ: "trial", days: 14)
        h.clock.advance(15 * Fixture.day)
        h.server.respond { _ in .status(403, #"{"reason":"trial_ended"}"#) }
        await #expect(throws: DeliveryKitError.rejected(.trialEnded)) { try await h.manager.startTrial() }
        guard case .locked(.trialEnded, let kept?) = h.manager.status else { Issue.record("expected locked with license"); return }
        #expect(kept.isTrial)
        // No more asking at launch.
        #expect(await h.manager.refreshIfDue() == .locked(.trialEnded))
    }

    @Test func aMacWithAPurchaseDoesNotStartATrial() async throws {
        let h = try Harness()
        h.install(days: 45)
        let license = try await h.manager.startTrial()
        #expect(license.kind == .purchase)
        #expect(h.server.requests.isEmpty)
    }

    @Test func verifiedEmailTrial() async throws {
        let h = try Harness()
        let trial = h.licenseJSON(typ: "trial", days: 14)
        h.server.respond { request in
            request.path == "trial/request" ? .status(202, #"{"status":"sent_if_available"}"#) : .ok(trial)
        }
        try await h.manager.requestTrialCode(email: "margaret@example.com")
        let license = try await h.manager.activateTrial(email: "margaret@example.com", code: "730245")
        #expect(license.isTrial)
        #expect(h.server.requests[0].body == ["email": "margaret@example.com", "device_id": Fixture.deviceID])
        #expect(h.server.requests[1].path == "trial/activate")
        #expect(h.server.requests[1].body["code"] == "730245")
    }

    @Test func aTrialCodeForABuyerActivatesThePurchase() async throws {
        let h = try Harness()
        let purchase = h.licenseJSON(typ: "license")
        h.server.respond { _ in .ok(purchase) }
        let license = try await h.manager.activateTrial(email: "ada@example.com", code: "111111")
        #expect(license.kind == .purchase)
        guard case .licensed = h.manager.status else { Issue.record("expected licensed"); return }
    }

    @Test(arguments: ["use_granted_access", "granted_access_ended", "no_trial"])
    func trialActivationReasonsAreTyped(_ reason: String) async throws {
        let h = try Harness()
        h.server.respond { _ in .status(403, #"{"reason":"\#(reason)"}"#) }
        await #expect(throws: DeliveryKitError.rejected(RejectionReason(rawValue: reason))) {
            try await h.manager.activateTrial(email: "a@b.co", code: "111111")
        }
        #expect(h.manager.status == .unlicensed)
    }

    @Test func deactivatesOnlyAfterTheServerConfirms() async throws {
        let h = try Harness()
        h.install(days: 45)
        h.server.respond { _ in .offline() }
        await #expect(throws: DeliveryKitError.network(.notConnectedToInternet)) { try await h.manager.deactivate() }
        #expect(h.manager.license != nil)

        h.server.respond { _ in .ok(#"{"status":"deactivated"}"#) }
        try await h.manager.deactivate()
        #expect(h.manager.status == .locked(.deactivated, nil))
        #expect(h.storage.read(StorageKey.deviceID) == Fixture.deviceID)
        #expect(h.server.requests.last?.path == "activation/deactivate")
    }

    @Test func deactivatingWithNoLicenseThrows() async throws {
        let h = try Harness()
        await #expect(throws: DeliveryKitError.noLicense) { try await h.manager.deactivate() }
    }

    @Test func readsTheOffer() async throws {
        let h = try Harness()
        h.server.respond { _ in
            .ok(#"{"trial_requires_email":true,"trial_days":14,"refund_days":null,"purchase_url":"https://deliverykit.app/w/your-studio/products/kite"}"#)
        }
        let offer = try await h.manager.offer()
        #expect(offer == Offer(trialDays: 14, trialRequiresEmail: true, refundDays: nil, purchaseURL: URL(string: "https://deliverykit.app/w/your-studio/products/kite")))
        #expect(h.server.requests.first?.method == "GET")
    }

    @Test func verifiesWithTheServer() async throws {
        let h = try Harness()
        h.install(days: 45)
        h.server.respond { _ in .ok(#"{"valid":true,"type":"license","expires_at":"2027-01-06T18:20:11+00:00"}"#) }
        let ok = try await h.manager.verifyWithServer()
        #expect(ok.isValid && ok.kind == .purchase && ok.reason == nil)
        #expect(ok.expiresAt == (try Date("2027-01-06T18:20:11+00:00", strategy: .iso8601)))

        h.server.respond { _ in .ok(#"{"valid":false,"reason":"deactivated"}"#) }
        let no = try await h.manager.verifyWithServer()
        #expect(!no.isValid && no.reason == .deactivated)
        // Verify changes nothing locally.
        #expect(h.manager.status.isActive)
    }

    @Test func readsTheRenewal() async throws {
        let h = try Harness()
        h.install(days: 45)
        h.server.respond { _ in
            .ok(#"{"kind":"subscription","state":"past_due","ends_at":"2027-11-22T18:20:11+00:00","discount_percent":null,"url":"https://billing.stripe.com/p/session/x"}"#)
        }
        let renewal = try #require(try await h.manager.renewal())
        #expect(renewal.kind == "subscription" && renewal.state == "past_due")
        #expect(renewal.url?.host == "billing.stripe.com")

        h.server.respond { _ in .status(404, #"{"reason":"nothing_to_renew"}"#) }
        #expect(try await h.manager.renewal() == nil)

        h.server.respond { _ in .status(404) }
        await #expect(throws: DeliveryKitError.unavailable) { try await h.manager.renewal() }
    }

    @Test func publishesStatusChanges() async throws {
        let h = try Harness()
        var seen: [LicenseStatus] = []
        let cancellable = h.manager.$status.sink { seen.append($0) }
        defer { cancellable.cancel() }
        let trial = h.licenseJSON(typ: "trial", days: 14)
        h.server.respond { _ in .ok(trial) }
        try await h.manager.startTrial()
        #expect(seen.count == 2)
        #expect(seen.first == .unlicensed)
    }
}

@Suite("Sparkle")
@MainActor
struct SparkleTests {
    let feed = URL(string: "https://deliverykit.app/w/your-studio/updates/01m7f3/appcast.xml")!

    @Test func sendsTheLicenseInAHeaderNotTheURL() throws {
        let h = try Harness()
        #expect(h.manager.sparkleHTTPHeaders().isEmpty)
        h.install(days: 45)
        let token = try #require(h.manager.license?.token)
        #expect(h.manager.sparkleHTTPHeaders() == ["X-DeliveryKit-License": token])

        let url = h.manager.sparkleFeedURL(feed)
        #expect(url.absoluteString == feed.absoluteString + "?build_version=48")
        #expect(!url.absoluteString.contains(token))
    }

    @Test func stripsALicenseAlreadyInTheFeedURLAndAsksForRecovery() throws {
        let h = try Harness()
        let old = URL(string: feed.absoluteString + "?license=abc.def&channel=beta")!
        let url = h.manager.sparkleFeedURL(old, recovery: true)
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(items.map(\.name) == ["channel", "build_version", "recovery"])
        #expect(items.last?.value == "1")
    }

    @Test func anExpiredLicenseIsStillOfferedForRecoveryBuilds() throws {
        let h = try Harness()
        h.install(days: 1)
        h.clock.advance(5 * Fixture.day)
        guard case .expired = h.manager.evaluate() else { Issue.record("expected expired"); return }
        #expect(h.manager.sparkleHTTPHeaders()["X-DeliveryKit-License"] != nil)
    }
}

import CryptoKit
import Foundation
import Testing
@testable import DeliveryKitLicensing

@Suite("Offline signature verification")
struct VerificationTests {
    let signer = TestSigner()
    var verifier: LicenseVerifier { try! LicenseVerifier(publicKey: signer.publicKeyBase64) }
    let iat = Fixture.start
    var exp: Date { iat + 45 * Fixture.day }

    @Test func acceptsALicenseSignedForThisAppAndDevice() throws {
        let token = signer.license(iat: iat, exp: exp, temporary: true)
        let license = try #require(verifier.verify(token, appID: Fixture.appID, deviceID: Fixture.deviceID))
        #expect(license.kind == .purchase)
        #expect(license.claims.isTemporary)
        #expect(license.claims.activationID == "01activation")
        #expect(license.issuedAt == iat)
        #expect(license.expiresAt == exp)
        #expect(license.token == token)
    }

    @Test func readsATrial() throws {
        let license = try #require(verifier.verify(signer.license(typ: "trial", iat: iat, exp: exp), appID: Fixture.appID, deviceID: Fixture.deviceID))
        #expect(license.isTrial)
    }

    @Test func rejectsALicenseSignedByAnotherKey() {
        let token = TestSigner().license(iat: iat, exp: exp)
        #expect(verifier.verify(token, appID: Fixture.appID, deviceID: Fixture.deviceID) == nil)
    }

    @Test func rejectsTamperedClaims() throws {
        let token = signer.license(iat: iat, exp: exp)
        let parts = token.split(separator: ".")
        var claims = try JSONSerialization.jsonObject(with: Base64URL.decode(parts[0])!) as! [String: Any]
        claims["exp"] = Int(exp.timeIntervalSince1970) + 365 * 86_400
        let forged = Base64URL.encode(try JSONSerialization.data(withJSONObject: claims)) + "." + parts[1]
        #expect(verifier.verify(forged, appID: Fixture.appID, deviceID: Fixture.deviceID) == nil)
    }

    @Test func rejectsALicenseForAnotherAppInTheSameWorkspace() {
        let token = signer.license(app: "01otherapp", iat: iat, exp: exp)
        #expect(verifier.verify(token, appID: Fixture.appID, deviceID: Fixture.deviceID) == nil)
        #expect(verifier.verifySignature(token) != nil)
    }

    @Test func rejectsALicenseCopiedFromAnotherMac() {
        let token = signer.license(deviceID: "another-mac-device", iat: iat, exp: exp)
        #expect(verifier.verify(token, appID: Fixture.appID, deviceID: Fixture.deviceID) == nil)
    }

    @Test(arguments: ["", "abc", "a.b.c", "....", "eyJ2IjoxfQ.not-a-signature"])
    func rejectsMalformedTokens(_ token: String) {
        #expect(verifier.verifySignature(token) == nil)
    }

    @Test func rejectsABadPublicKey() {
        #expect(throws: DeliveryKitError.invalidPublicKey) { try LicenseVerifier(publicKey: "not base64!") }
        #expect(throws: DeliveryKitError.invalidPublicKey) { try LicenseVerifier(publicKey: Data([1, 2, 3]).base64EncodedString()) }
    }

    @Test func descriptionNeverPrintsTheToken() throws {
        let token = signer.license(iat: iat, exp: exp)
        let license = try #require(verifier.verify(token, appID: Fixture.appID, deviceID: Fixture.deviceID))
        #expect(!String(describing: license).contains(token))
        #expect(!String(reflecting: license).contains(token))
    }
}

@Suite("Device identity")
struct DeviceIdentityTests {
    @Test func hashesTheAppIDWithTheHardwareUUID() {
        let storage = InMemoryStorage()
        let id = DeviceIdentity.resolve(appID: "app1", storage: storage, hardwareUUID: { "HW-UUID" })
        let expected = SHA256.hash(data: Data("app1|HW-UUID".utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(id == expected)
        #expect(storage.read(StorageKey.deviceID) == expected)
    }

    @Test func differsPerApp() {
        let a = DeviceIdentity.resolve(appID: "app1", storage: InMemoryStorage(), hardwareUUID: { "HW" })
        let b = DeviceIdentity.resolve(appID: "app2", storage: InMemoryStorage(), hardwareUUID: { "HW" })
        #expect(a != b)
    }

    @Test func fallsBackToARandomIDAndKeepsIt() {
        let storage = InMemoryStorage()
        let first = DeviceIdentity.resolve(appID: "app1", storage: storage, hardwareUUID: { nil })
        #expect(UUID(uuidString: first) != nil)
        let again = DeviceIdentity.resolve(appID: "app1", storage: storage, hardwareUUID: { "HW" })
        #expect(again == first)
    }

    @Test func movesALegacyIDIntoStorage() {
        let storage = InMemoryStorage()
        let id = DeviceIdentity.resolve(appID: "app1", storage: storage, legacyDeviceID: "5C1F2A7E-9B41-4E0B", hardwareUUID: { "HW" })
        #expect(id == "5C1F2A7E-9B41-4E0B")
        #expect(storage.read(StorageKey.deviceID) == id)
    }

    @Test func readsThisMacsHardwareUUID() {
        // Real IOKit call; every Mac has one.
        #expect(DeviceIdentity.hardwareUUID()?.isEmpty == false)
    }

    @Test func matchesTheServersDeviceHash() {
        // PHP: hash('sha256', $file->public_id.'|'.$deviceId)
        #expect(DeviceIdentity.deviceHash(appID: "a", deviceID: "b") == "0eab8a0a3380abf4c7d1fb0b43b66aafbb64a4b953e4eb2dccca579461912d0c")
    }
}

@Suite("Keychain storage")
struct KeychainStorageTests {
    @Test func roundTripsAndDeletes() {
        let storage = KeychainStorage(service: "app.deliverykit.tests.\(UUID().uuidString)")
        defer { storage.delete("value") }
        #expect(storage.read("value") == nil)
        storage.write("one", for: "value")
        #expect(storage.read("value") == "one")
        storage.write("two", for: "value")
        #expect(storage.read("value") == "two")
        storage.delete("value")
        #expect(storage.read("value") == nil)
    }
}

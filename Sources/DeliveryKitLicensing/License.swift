import CryptoKit
import Foundation

/// A license DeliveryKit signed for this app and this Mac.
///
/// A license is proof of purchase (or of a running trial). It is a bearer credential:
/// DeliveryKit's refresh and deactivate calls accept it on its own. Keep it out of logs,
/// crash reports and analytics; `description` and `debugDescription` never print it.
public struct License: Sendable, Equatable {
    /// The signed license string, `claims.signature`, as DeliveryKit issued it.
    /// Send it to your own services, which can check it with ``LicenseManager/verifyWithServer()``
    /// or DeliveryKit's `/activation/verify`.
    public let token: String
    /// The verified claims inside the license.
    public let claims: Claims

    /// What kind of access a license grants.
    public enum Kind: String, Sendable, Equatable {
        /// Activated against a purchase.
        case purchase = "license"
        /// A free trial that has not been bought yet.
        case trial
    }

    /// The signed claims, decoded after the signature has been checked.
    public struct Claims: Sendable, Equatable {
        /// `license` for a purchase, `trial` for a free trial.
        public let kind: Kind
        /// Access the seller gave someone for a set number of days, rather than a sale.
        public let isTemporary: Bool
        /// The app (DeliveryKit file) this license is for.
        public let appID: String
        /// This activation's ID in DeliveryKit.
        public let activationID: String
        /// SHA-256 hex of `appID|deviceID`.
        public let deviceHash: String
        /// When DeliveryKit signed it, by DeliveryKit's own clock.
        public let issuedAt: Date
        /// When it stops being valid.
        public let expiresAt: Date
    }

    public var kind: Kind { claims.kind }
    public var isTrial: Bool { claims.kind == .trial }
    public var expiresAt: Date { claims.expiresAt }
    public var issuedAt: Date { claims.issuedAt }
}

extension License: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        "License(\(claims.kind.rawValue), activation: \(claims.activationID), expires: \(claims.expiresAt))"
    }

    public var debugDescription: String { description }
}

/// Checks a license's Ed25519 signature, app and device with no network call.
public struct LicenseVerifier: Sendable {
    private let publicKey: Curve25519.Signing.PublicKey

    /// - Parameter publicKey: The base64 Ed25519 public key from the app file's settings
    ///   (or `GET /license-key`).
    /// - Throws: ``DeliveryKitError/invalidPublicKey`` if it is not a base64 32-byte key.
    public init(publicKey: String) throws {
        guard let data = Data(base64Encoded: publicKey.trimmingCharacters(in: .whitespacesAndNewlines)),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: data)
        else { throw DeliveryKitError.invalidPublicKey }
        self.publicKey = key
    }

    public init(publicKey: Curve25519.Signing.PublicKey) {
        self.publicKey = publicKey
    }

    /// The license, if its signature is good and it was issued for this app and device.
    /// Says nothing about expiry: compare ``License/expiresAt`` with a trusted time.
    ///
    /// One key signs every license in a DeliveryKit workspace, so the signature alone is not
    /// enough: a license for another of the seller's apps, or one copied from another Mac,
    /// is signed correctly and is still not this copy's.
    public func verify(_ token: String, appID: String, deviceID: String) -> License? {
        guard let license = verifySignature(token),
              license.claims.appID == appID,
              license.claims.deviceHash == DeviceIdentity.deviceHash(appID: appID, deviceID: deviceID)
        else { return nil }
        return license
    }

    /// The license, if its signature is good. Does not check the app, the device or expiry.
    public func verifySignature(_ token: String) -> License? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let signature = Base64URL.decode(parts[1]),
              let body = Base64URL.decode(parts[0]),
              publicKey.isValidSignature(signature, for: Data(parts[0].utf8)),
              let raw = try? JSONDecoder().decode(RawClaims.self, from: body),
              let kind = License.Kind(rawValue: raw.typ)
        else { return nil }
        return License(token: token, claims: .init(
            kind: kind,
            isTemporary: raw.temporary ?? false,
            appID: raw.app,
            activationID: raw.sub,
            deviceHash: raw.dev,
            issuedAt: Date(timeIntervalSince1970: raw.iat),
            expiresAt: Date(timeIntervalSince1970: raw.exp)
        ))
    }

    private struct RawClaims: Decodable {
        let typ: String
        let temporary: Bool?
        let app: String
        let sub: String
        let dev: String
        let iat: TimeInterval
        let exp: TimeInterval
    }
}

enum Base64URL {
    static func decode(_ text: Substring) -> Data? {
        var s = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        return Data(base64Encoded: s)
    }

    static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

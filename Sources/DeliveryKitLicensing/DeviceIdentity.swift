import CryptoKit
import Foundation
import IOKit
import SystemConfiguration

/// The stable ID DeliveryKit knows this Mac by.
public enum DeviceIdentity {
    /// The device ID kept in storage, making and saving one the first time.
    ///
    /// It is a SHA-256 of `appID|IOPlatformUUID`, so it survives a reinstall and deleting the app's
    /// data, cannot be copied to another Mac, and the raw hardware identifier never leaves the Mac.
    /// If the hardware UUID cannot be read, a random UUID is saved instead. Once saved it is read
    /// back from storage, so it never changes under an activated copy.
    ///
    /// - Parameter legacyDeviceID: An ID an earlier build of your app already used (for example a
    ///   random ID in `UserDefaults`). It is moved into storage instead of making a new one, so
    ///   existing licenses, which are tied to it, keep working.
    static func resolve(
        appID: String,
        storage: SecureStorage,
        legacyDeviceID: String? = nil,
        hardwareUUID: () -> String? = DeviceIdentity.hardwareUUID
    ) -> String {
        let saved = Result { try storage.readChecked(StorageKey.deviceID) }
        if let id = try? saved.get(), !id.isEmpty { return id }
        let made = legacyDeviceID.flatMap { $0.count >= 8 && $0.count <= 128 ? $0 : nil }
            ?? hardwareUUID().map { sha256Hex("\(appID)|\($0)") }
            ?? UUID().uuidString
        if case .success = saved { storage.write(made, for: StorageKey.deviceID) }
        return made
    }

    /// This Mac's `IOPlatformUUID`, or nil if it cannot be read. Works in a sandboxed app.
    public static func hardwareUUID() -> String? {
        let platform = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard platform != 0 else { return nil }
        defer { IOObjectRelease(platform) }
        return IORegistryEntryCreateCFProperty(platform, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String
    }

    /// The `dev` claim DeliveryKit puts in a license: SHA-256 hex of `appID|deviceID`.
    public static func deviceHash(appID: String, deviceID: String) -> String {
        sha256Hex("\(appID)|\(deviceID)")
    }

    /// The name the Mac goes by in Sharing settings, which the seller sees in their dashboard.
    public static func computerName() -> String? {
        SCDynamicStoreCopyComputerName(nil, nil) as String?
    }

    static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

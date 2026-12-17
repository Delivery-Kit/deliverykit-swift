import Foundation

/// What the package needs to know about your app. Copy the first two values from the app file's
/// settings in DeliveryKit.
public struct LicenseConfiguration: Sendable {
    /// The app's API address, such as `https://deliverykit.app/api/apps/your-studio/01m7f3…`.
    /// Its last path component is the app's ID.
    public var apiURL: URL
    /// The base64 Ed25519 public key that verifies the workspace's licenses. Ship it in the app;
    /// it is meant to be public.
    public var publicKey: String
    /// The Keychain service the license, device ID and clock floor are stored under.
    public var keychainService: String
    /// Your app's `CFBundleVersion`, sent so the seller's dashboard shows which build each copy runs.
    public var buildVersion: String?
    /// The name the seller sees beside this Mac in their dashboard.
    public var deviceName: String?
    /// A device ID an earlier build of your app already used, to move into the Keychain instead of
    /// making a new one. Existing licenses are tied to it. See ``DeviceIdentity``.
    public var legacyDeviceID: String?
    /// What an earlier build of your app saved with its own client, imported once so buyers keep their
    /// access. Pass it with ``legacyDeviceID``. See ``LegacyLicense``.
    public var legacyLicense: LegacyLicense?
    /// The session requests go through.
    public var session: URLSession
    /// How long to wait after a refresh that did not get an answer.
    public var retryPolicy: RetryPolicy
    /// When a license is due for its re-check.
    public var refreshSchedule: RefreshSchedule

    public init(
        apiURL: URL,
        publicKey: String,
        keychainService: String? = nil,
        buildVersion: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
        deviceName: String? = DeviceIdentity.computerName(),
        legacyDeviceID: String? = nil,
        legacyLicense: LegacyLicense? = nil,
        session: URLSession = .shared,
        retryPolicy: RetryPolicy = .default,
        refreshSchedule: RefreshSchedule = .default
    ) {
        self.apiURL = apiURL
        self.publicKey = publicKey
        self.keychainService = keychainService ?? "\(Bundle.main.bundleIdentifier ?? "app").deliverykit-license"
        self.buildVersion = buildVersion
        self.deviceName = deviceName
        self.legacyDeviceID = legacyDeviceID
        self.legacyLicense = legacyLicense
        self.session = session
        self.retryPolicy = retryPolicy
        self.refreshSchedule = refreshSchedule
    }

    /// The app's ID in DeliveryKit: the last path component of ``apiURL``.
    public var appID: String { apiURL.lastPathComponent }
}

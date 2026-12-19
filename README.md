# DeliveryKitLicensing

License activation, free trials and offline license checks for Mac apps sold through [DeliveryKit](https://deliverykit.app).

A buyer types the email they paid with, gets a six-digit code, and your app receives an Ed25519-signed license that it checks on its own from then on. This package does all of that for you, along with the parts that are easy to get wrong: it keeps the license in the Keychain, guards against clock rollback, and retries temporary failures without discarding a signed license.

- macOS 13 or later; build with Swift 6 or later (Xcode 16+)
- No third-party dependencies: Foundation, CryptoKit, Combine, IOKit, Security and SystemConfiguration
- For an App Sandbox build, enable **Outgoing Connections (Client)** to reach DeliveryKit

> Mac app licensing is in early access for approved DeliveryKit Pro workspaces.

## 1. Turn on activation in DeliveryKit

1. In [Files → Create file](https://deliverykit.app/dashboard/files/create), choose **Upload** and select your signed Mac app archive. Turn on **Publish Sparkle updates**, enter the build number and EdDSA signature, and save. See [how to sign and publish the first build](https://deliverykit.app/guides/sparkle-updates-for-mac-apps#1-turn-on-the-update-feed).
2. Open **Licensing**, turn on **Require activation**, optionally set **Devices per purchase**, and save. In [Products](https://deliverykit.app/dashboard/products), attach this file to the product you sell.
3. Under **Licensing → Developer reference**, expand **License API URL, calls and public key**. Copy the **License API URL** and **License public key (Ed25519)** for step 3 below. This key verifies licenses; it is separate from Sparkle’s update signing key.

## 2. Add the package

In Xcode, choose **File › Add Package Dependencies…** and enter the repository URL. Or add it to `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/Delivery-Kit/deliverykit-swift", from: "0.1.0"),
],
targets: [
    .target(name: "Kite", dependencies: [
        .product(name: "DeliveryKitLicensing", package: "deliverykit-swift"),
    ]),
]
```

## 3. Create a `LicenseManager` at launch

```swift
import DeliveryKitLicensing
import SwiftUI

@main @MainActor
struct KiteApp: App {
    private let licensing: LicenseManager?

    init() {
        if let address = Bundle.main.object(forInfoDictionaryKey: "DeliveryKitAPIURL") as? String,
           let apiURL = URL(string: address), apiURL.scheme == "https",
           let key = Bundle.main.object(forInfoDictionaryKey: "DeliveryKitPublicKey") as? String {
            licensing = try? LicenseManager(configuration: .init(apiURL: apiURL, publicKey: key))
        } else {
            licensing = nil
        }
    }

    var body: some Scene {
        WindowGroup {
            if let licensing {
                ContentView()
                    .environmentObject(licensing)
                    .task { licensing.startAutomaticRefresh() }
            } else {
                Text("Licensing isn't configured for this build.")
            }
        }
    }
}
```

Add `DeliveryKitAPIURL` and `DeliveryKitPublicKey` as strings in the app's Info.plist using the values you copied. Use the public key, never the private signing key. The example shows a configuration error instead of crashing if the values are missing or the key cannot be decoded.

`startAutomaticRefresh()` checks right away and then about once a day while the app runs. It re-checks a purchase license when it's 30 days old or within 7 days of expiring, and a trial once a day. While the buyer can still refund themselves (the offer's `refundDays`, counted from activation), it re-checks a purchase daily, so a refunded copy stops within about a day. If you'd rather schedule checks yourself, call `await licensing.refreshIfDue()` at launch and about once a day.

## 4. Show the right screen

`status` is published, so SwiftUI updates when it changes. Working it out never touches the network.

```swift
struct ContentView: View {
    @EnvironmentObject var licensing: LicenseManager

    var body: some View {
        switch licensing.status {
        case .licensed, .trial:
            MainView()
        case .unlicensed:
            WelcomeView()                 // start a trial, or activate
        case .expired(let license):
            if license.isTrial {
                BuyView()
            } else {
                ReconnectView()
            }
        case .locked(let reason, _):
            LockedView(reason: reason)    // .subscriptionEnded, .trialEnded, .purchaseNoLongerValid, …
        }
    }
}
```

| Status | Meaning |
| --- | --- |
| `.unlicensed` | There's no license on this Mac. |
| `.licensed(License)` | Activated against a purchase. `license.claims.isTemporary` is true for access the seller granted for a set time. |
| `.trial(License)` | On a free trial until `license.expiresAt`. |
| `.expired(License)` | The license ran out before it could be refreshed. A refresh can still renew a purchase license. |
| `.locked(reason, License?)` | DeliveryKit said no. The license is kept for `.subscriptionEnded` (renewing unlocks it) and for `.trialEnded`. |

Use your own views for each state. `status.isActive` is true only for `.licensed` and `.trial`. On the reconnect screen, a user can retry with `await licensing.refreshIfDue(force: true)`.

## 5. Activate with an emailed code

```swift
try await licensing.requestActivationCode(email: email)
// DeliveryKit answers the same whether or not the address bought the app,
// so show "Check your email" either way.

do {
    try await licensing.activate(email: email, code: code)
} catch .invalidRequest(_, let message) {
    show(message)        // wrong or expired code, no current access, or the device limit
} catch {
    show(error.localizedDescription)
}
```

The package's throwing calls use typed throws (`throws(DeliveryKitError)`):

| Error | When |
| --- | --- |
| `.rejected(RejectionReason)` | `403`: a definite no, such as `.trialEnded` or `.purchaseNoLongerValid` |
| `.invalidRequest(field:message:)` | `422`: `field` is `code`, `device` or a request field. `message` can be shown to the buyer |
| `.unavailable` | `404`: the call isn't open for this app right now |
| `.rateLimited(retryAfter:)` | `429` |
| `.serverError(status:retryAfter:)` | `5xx` |
| `.network(URLError.Code)` | Offline, DNS, TLS or timeout |
| `.invalidLicense` | DeliveryKit returned a license that fails the local check. This almost always means the public key or API address is wrong |
| `.noLicense`, `.invalidPublicKey`, `.unexpectedResponse(status:)` | |

`error.isTransient` marks network and server responses worth retrying. Other errors, such as an incorrect activation code, can also leave the current license unchanged.

## 6. Free trials

```swift
let offer = try await licensing.offer()          // trialDays, trialRequiresEmail, refundDays, purchaseURL
// licensing.lastOffer keeps the latest answer, for wording screens offline.

if offer.trialRequiresEmail {
    try await licensing.requestTrialCode(email: email)
    let license = try await licensing.activateTrial(email: email, code: code)
    // If that address already bought the app, this is a full license: check license.kind.
} else {
    try await licensing.startTrial()             // safe to call at every launch; never extends the trial
}
```

`startTrial()` returns an existing purchase license, even if it needs to be refreshed. It throws `.rejected(.emailRequired)` when trials need a verified email. It throws `.rejected(.trialEnded)` once the trial is over, which also locks the app: show **Buy** (`offer.purchaseURL`) and **Activate**.

## 7. Re-checks, retries and the clock

This happens automatically. Here is what the package does:

- **Only a `403` that ends or revokes this copy's access locks the app.** `subscription_ended` keeps the license so the buyer can renew. `purchase_no_longer_valid`, `deactivated` and `not_activated` remove it.
- **A failed check does not remove the license.** Being offline, a `404`, a `429` or a `5xx` keeps the current license working until it expires. The next attempt waits about an hour, then doubles up to 24 hours, with jitter. It never comes sooner than a `Retry-After`. You can tune this with `RetryPolicy`.
- **Setting the clock back gains nothing.** "Now" is the latest of the system clock, the latest time this copy has already seen (stored in the Keychain) and the license's `iat`, which is DeliveryKit's own clock. A fresh license from DeliveryKit resets that floor, so a Mac whose clock once ran ahead isn't locked out for good.

`refreshIfDue(force: true)` refreshes immediately. Use it after the buyer says they've renewed.

## 8. Deactivate, renew, verify

```swift
try await licensing.deactivate()                 // frees this Mac; the license is forgotten only after DeliveryKit confirms,
                                                 // and status becomes .locked(.deactivated, nil) until it's activated again
let renewal = try await licensing.renewal()      // nil for a one-time purchase; otherwise state, endsAt and a renewal URL
let answer = try await licensing.verifyWithServer()   // read-only: valid, kind, expiresAt or reason
```

## 9. Sparkle updates for license holders

If the app file has **Updates for license holders only** turned on, give Sparkle the license in a header. Don't put it in the feed URL, where it could end up in logs and proxies:

```swift
// Whenever the license changes (at launch, and after activating or refreshing):
updater.httpHeaders = licensing.sparkleHTTPHeaders()      // ["X-DeliveryKit-License": "<license>"]

// SPUUpdaterDelegate
func feedURLString(for updater: SPUUpdater) -> String? {
    licensing.sparkleFeedURL(feedURL).absoluteString       // adds build_version, never the license
}
```

DeliveryKit accepts `X-DeliveryKit-License` on both requests and does not echo it into the appcast's download URLs. This requires the DeliveryKit feed that supports that header. Sparkle's `httpHeaders` also apply to downloads and release-note requests, so only use them with your trusted HTTPS DeliveryKit feed and its update resources. `sparkleFeedURL(_:recovery: true)` asks only for a build the seller marked as a recovery build, for a copy whose license or trial has ended.

Use your Sparkle signing key to sign releases. Its public key (`SUPublicEDKey`) is separate from your DeliveryKit license-verification key.

## Device ID

The device ID is SHA-256(`appID|IOPlatformUUID`), stored in the Keychain the first time it's made. It survives a reinstall as long as the Keychain item remains, and the package never sends the raw hardware identifier. If the hardware UUID can't be read, a random ID is stored instead.

## Moving from a hand-written client

If your app already shipped with its own client, pass what it stored so buyers keep their access with nothing to do. `legacyDeviceID` is the ID it used; existing licenses are tied to it, so changing it would make every buyer activate again. `legacyLicense` is the license and state it kept:

```swift
let defaults = UserDefaults.standard
LicenseConfiguration(apiURL: api, publicKey: key,
    legacyDeviceID: defaults.string(forKey: "DeliveryKitDevice"),
    legacyLicense: LegacyLicense(
        token: defaults.string(forKey: "DeliveryKitLicense"),
        lockReason: defaults.bool(forKey: "SubscriptionEnded") ? .subscriptionEnded : nil,
        activatedAt: defaults.object(forKey: "ActivatedAt") as? Date))
```

The manager imports it when it starts:

- The license is imported only if it verifies for this app and that device ID, as any license from DeliveryKit is checked.
- Nothing is sent to DeliveryKit: no device slot is used, no code is emailed and no license is reissued.
- The same values are imported once. A license this build already has is replaced only by a newer one, so if the earlier build is opened again and activates or refreshes, the next launch picks that up.
- A changed record with no token and a `notActivated`, `deactivated` or `purchaseNoLongerValid` lock clears the stored license and refresh backoff. A missing token alone does not.
- Nothing is deleted from `UserDefaults`, so the earlier build still works if it's opened again. To keep it current, write the license back there when `status` changes.

If the Keychain can't be read, `storageAvailable` is false. At launch the manager can still verify the legacy token against the app and device. Later it uses the last evaluated status and continues checking expiration. Leave your mirror alone until `evaluate()` can read storage again. Custom storage implementations can throw from `readChecked(_:)` to distinguish inaccessible items from missing ones.

## Keep the license to yourself

A license is a bearer credential: refresh and deactivate accept it on its own. Don't log it, put it in crash reports or analytics, or show it in your interface. `License.description` never prints the token.

## Offline verification without the manager

```swift
let verifier = try LicenseVerifier(publicKey: "q2X8…hQ=")
if let license = verifier.verify(token, appID: appID, deviceID: deviceID), license.expiresAt > .now { … }
```

## Testing your app

Pass `InMemoryStorage()` and your own `LicenseClock` to `LicenseManager(configuration:storage:clock:)` in previews and tests. Set `LicenseConfiguration.session` to a `URLSession` that uses a `URLProtocol` stub to fake DeliveryKit. The package's own tests do exactly this (`Tests/DeliveryKitLicensingTests/Support.swift`).

```sh
swift test
```

## API reference

- [Mac app licensing API reference](https://deliverykit.app/guides/mac-app-licensing-api)
- [How to add license activation to a Mac app](https://deliverykit.app/guides/add-license-activation-to-a-mac-app)
- [How to offer a free trial for a Mac app](https://deliverykit.app/guides/free-trials-for-mac-apps)
- [How to ship Mac app updates with Sparkle](https://deliverykit.app/guides/sparkle-updates-for-mac-apps)

## License

MIT. See [LICENSE](LICENSE).

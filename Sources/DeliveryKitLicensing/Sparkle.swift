import Foundation

/// Hands the license to Sparkle in a request header, so it never sits in the feed URL.
///
/// The package does not depend on Sparkle. Wire these into your own updater:
///
/// ```swift
/// // When the license changes (at launch, and after activating or refreshing):
/// updater.httpHeaders = licensing.sparkleHTTPHeaders()
///
/// // SPUUpdaterDelegate
/// func feedURLString(for updater: SPUUpdater) -> String? {
///     licensing.sparkleFeedURL(feed).absoluteString
/// }
/// ```
///
/// DeliveryKit's update feed accepts the license in the `X-DeliveryKit-License` header.
/// Sparkle sends `httpHeaders` on the appcast request and the update download. Use these headers
/// only with your HTTPS DeliveryKit feed and its download, not other feeds.
extension LicenseManager {
    /// `X-DeliveryKit-License: <license>` for the stored license, or an empty dictionary when there is none.
    ///
    /// Includes an expired or locked license on purpose: DeliveryKit decides whether it still gets updates,
    /// and an expired copy can still install a build the seller marked as a recovery build.
    public func sparkleHTTPHeaders() -> [String: String] {
        guard let token = license?.token else { return [:] }
        return ["X-DeliveryKit-License": token]
    }

    /// The feed URL with this copy's build number added, so the seller's dashboard shows which build each
    /// copy runs (DeliveryKit reads `build_version` from the feed URL's query). Never adds the license.
    ///
    /// - Parameters:
    ///   - feed: The app file's feed address, `…/updates/{app}/appcast.xml`.
    ///   - recovery: Ask only for a recovery build, for a copy whose license or trial has ended. The feed
    ///     answers `404` when there is none, and `X-DeliveryKit-Recovery-Build` when there is.
    public func sparkleFeedURL(_ feed: URL, recovery: Bool = false) -> URL {
        guard var components = URLComponents(url: feed, resolvingAgainstBaseURL: false) else { return feed }
        var items = (components.queryItems ?? []).filter { !["license", "build_version", "recovery"].contains($0.name) }
        if let build = configuration.buildVersion, !build.isEmpty { items.append(URLQueryItem(name: "build_version", value: build)) }
        if recovery { items.append(URLQueryItem(name: "recovery", value: "1")) }
        components.queryItems = items.isEmpty ? nil : items
        return components.url ?? feed
    }
}

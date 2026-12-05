// Everything the updater needs to know about "who we are" and "whom we
// trust", in one value. The app builds it with `forRunningApp()`; the
// self-test builds its own with a throwaway key pair and temp directories.

import Foundation

public struct UpdateConfig: Sendable {
    // MARK: Constants

    /// The bundle identifier every update must carry.
    public static let bundleIdentifier = "dev.clacktile.Clacktile"

    /// Public half of the Ed25519 key that signs release zips (base64 of the
    /// 32-byte raw representation). The private half lives only in the
    /// maintainer's login keychain (service "dev.clacktile.update-signing",
    /// account "ed25519-private"); see docs/RELEASING.md. Changing this value
    /// means copies built with the old value refuse every future update.
    public static let publicKeyBase64 = "SJPNPGvgvLyBNTYIXuweWQ/8bPNFzFhjZqvBJgRabnQ="

    /// The appcast: always the newest release's `appcast.json` asset.
    public static let defaultFeedURL =
        URL(string: "https://github.com/tirthjivani/clacktile/releases/latest/download/appcast.json")!

    /// Beta channel: a fixed pre-release ("beta-channel") whose appcast.json
    /// always names the newest build, beta or stable. GitHub's /latest
    /// skips pre-releases, so stable users never see betas.
    public static let betaFeedURL =
        URL(string: "https://github.com/tirthjivani/clacktile/releases/download/beta-channel/appcast.json")!

    /// `defaults write dev.clacktile.Clacktile BetaUpdates -bool YES` joins
    /// the beta channel (NO leaves it; you stay on your build until the next
    /// stable release is newer).
    public static let betaUpdatesDefaultsKey = "BetaUpdates"

    /// `defaults write dev.clacktile.Clacktile UpdateFeedURL <url>` overrides
    /// the feed. An override also permits file:// and http://127.0.0.1 URLs
    /// (for testing); signatures are checked exactly the same way.
    public static let feedURLDefaultsKey = "UpdateFeedURL"

    /// First automatic check after launch, then one per interval.
    public static let firstCheckDelay: TimeInterval = 20
    public static let checkInterval: TimeInterval = 24 * 60 * 60

    /// Sanity limits: a feed is a few hundred bytes, an app zip ~1-2 MB.
    public static let maxFeedBytes = 256 * 1024
    public static let maxArchiveBytes = 200 * 1024 * 1024

    // MARK: Values

    public var feedURL: URL
    /// Raw 32-byte Ed25519 public key.
    public var publicKey: Data
    public var bundleIdentifier: String
    /// The running app's marketing version and build number.
    public var currentVersion: String
    public var currentBuild: Int
    /// file:// and loopback http:// URLs are accepted (test override only).
    public var allowsTestURLs: Bool
    /// Downloads and unpacked bundles go in per-version folders under here.
    public var cacheDirectory: URL
    /// Which code signature a new bundle must satisfy (beyond being valid).
    public var signerPolicy: SignerPolicy
    /// Sent as the User-Agent.
    public var userAgent: String { "Clacktile/\(currentVersion) (build \(currentBuild))" }

    public enum SignerPolicy: Sendable, Equatable {
        /// Production: if the running app is signed with a real certificate,
        /// the new bundle must satisfy the running app's designated
        /// requirement (same bundle id and certificate). Ad-hoc builds have no
        /// stable identity to compare, so only validity is checked.
        case matchRunningAppIfSigned
        /// Test: the new bundle must satisfy this bundle's designated requirement.
        case matchBundle(URL)
        /// Only check that the signature is valid.
        case validOnly
    }

    public init(feedURL: URL, publicKey: Data, bundleIdentifier: String = UpdateConfig.bundleIdentifier,
                currentVersion: String, currentBuild: Int, allowsTestURLs: Bool,
                cacheDirectory: URL, signerPolicy: SignerPolicy) {
        self.feedURL = feedURL
        self.publicKey = publicKey
        self.bundleIdentifier = bundleIdentifier
        self.currentVersion = currentVersion
        self.currentBuild = currentBuild
        self.allowsTestURLs = allowsTestURLs
        self.cacheDirectory = cacheDirectory
        self.signerPolicy = signerPolicy
    }

    /// ~/Library/Caches/Clacktile/Updates
    public static var defaultCacheDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Caches")
        return caches.appendingPathComponent("Clacktile/Updates", isDirectory: true)
    }

    /// The configuration for this process. Reads the bundle's version and
    /// build (a bare `swift run` binary reports 0.0.0 / 0) and the optional
    /// feed override.
    public static func forRunningApp(bundle: Bundle = .main, defaults: UserDefaults = .standard) -> UpdateConfig {
        let info = bundle.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "0.0.0"
        let build = Int(info["CFBundleVersion"] as? String ?? "") ?? 0
        var feed = defaults.bool(forKey: betaUpdatesDefaultsKey) ? betaFeedURL : defaultFeedURL
        var override = false
        if let raw = defaults.string(forKey: feedURLDefaultsKey)?.trimmingCharacters(in: .whitespaces),
           !raw.isEmpty, let url = URL(string: raw), url.scheme != nil {
            feed = url
            override = true
        }
        return UpdateConfig(
            feedURL: feed,
            publicKey: Data(base64Encoded: publicKeyBase64) ?? Data(),
            currentVersion: version,
            currentBuild: build,
            allowsTestURLs: override,
            cacheDirectory: defaultCacheDirectory,
            signerPolicy: .matchRunningAppIfSigned)
    }

    /// HTTPS always; file:// and loopback http:// only with the test override.
    public func permits(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "https":
            return url.host?.isEmpty == false
        case "file":
            return allowsTestURLs
        case "http":
            guard allowsTestURLs, let host = url.host?.lowercased() else { return false }
            return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
        default:
            return false
        }
    }
}

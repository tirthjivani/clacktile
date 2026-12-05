// The appcast: one small JSON object describing the newest release.
//
//   {"version":"1.0.1","build":12,"minimumSystemVersion":"13.0",
//    "url":"https://github.com/tirthjivani/clacktile/releases/download/v1.0.1/Clacktile-1.0.1.zip",
//    "length":123456,"sha256":"<hex>","ed25519":"<base64 signature of the zip bytes>",
//    "notes":"…","publishedAt":"2026-12-06T12:00:00Z"}
//
// The feed itself is not signed: everything that matters (the zip) is
// covered by the Ed25519 signature, and the zip's contents are checked
// against the feed's version and build after unpacking. A tampered feed can
// at worst point at an old, genuinely signed release, which the build
// number check refuses.

import Foundation

public struct UpdateFeed: Codable, Equatable, Sendable {
    public var version: String
    public var build: Int
    public var minimumSystemVersion: String?
    public var url: String
    public var length: Int
    public var sha256: String
    public var ed25519: String
    public var notes: String?
    public var publishedAt: String?

    public init(version: String, build: Int, minimumSystemVersion: String?, url: String, length: Int,
                sha256: String, ed25519: String, notes: String?, publishedAt: String?) {
        self.version = version
        self.build = build
        self.minimumSystemVersion = minimumSystemVersion
        self.url = url
        self.length = length
        self.sha256 = sha256
        self.ed25519 = ed25519
        self.notes = notes
        self.publishedAt = publishedAt
    }

    public var archiveURL: URL? { URL(string: url) }

    /// Decodes and validates. Field values end up in file paths and alerts,
    /// so they are checked strictly here, once.
    public static func parse(_ data: Data) throws -> UpdateFeed {
        guard data.count <= UpdateConfig.maxFeedBytes else { throw UpdateError.invalidFeed("feed is too large") }
        let feed: UpdateFeed
        do {
            feed = try JSONDecoder().decode(UpdateFeed.self, from: data)
        } catch {
            throw UpdateError.invalidFeed("not valid appcast JSON (\(error.localizedDescription))")
        }
        try feed.validate()
        return feed
    }

    public func validate() throws {
        guard AppVersion(version) != nil, version.count <= 32 else {
            throw UpdateError.invalidFeed("bad version “\(version.prefix(40))”")
        }
        guard build > 0 else { throw UpdateError.invalidFeed("bad build number \(build)") }
        if let min = minimumSystemVersion, AppVersion(min) == nil {
            throw UpdateError.invalidFeed("bad minimumSystemVersion “\(min.prefix(40))”")
        }
        guard let u = archiveURL, u.scheme != nil else { throw UpdateError.invalidFeed("bad url") }
        guard length > 0, length <= UpdateConfig.maxArchiveBytes else {
            throw UpdateError.invalidFeed("bad length \(length)")
        }
        guard sha256.count == 64, sha256.allSatisfy(\.isHexDigit) else {
            throw UpdateError.invalidFeed("bad sha256")
        }
        guard let sig = Data(base64Encoded: ed25519), sig.count == 64 else {
            throw UpdateError.invalidFeed("bad ed25519 signature encoding")
        }
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

/// Dotted numeric version ("1", "1.0", "1.0.1", "13.0.2"); missing trailing
/// components compare as zero, so 1.0 == 1.0.0.
public struct AppVersion: Comparable, CustomStringConvertible, Sendable {
    public let components: [Int]

    public init?(_ string: String) {
        let parts = string.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return nil }
        var comps: [Int] = []
        for p in parts {
            guard !p.isEmpty, p.count <= 6, p.allSatisfy(\.isASCII), p.allSatisfy(\.isNumber),
                  let n = Int(p) else { return nil }
            comps.append(n)
        }
        components = comps
    }

    public init(_ os: OperatingSystemVersion) {
        components = [os.majorVersion, os.minorVersion, os.patchVersion]
    }

    public var description: String { components.map(String.init).joined(separator: ".") }

    private func padded(_ n: Int) -> [Int] { components + Array(repeating: 0, count: max(0, n - components.count)) }

    public static func < (a: AppVersion, b: AppVersion) -> Bool {
        let n = max(a.components.count, b.components.count)
        return a.padded(n).lexicographicallyPrecedes(b.padded(n))
    }

    public static func == (a: AppVersion, b: AppVersion) -> Bool {
        let n = max(a.components.count, b.components.count)
        return a.padded(n) == b.padded(n)
    }
}

public enum UpdateDecision: Equatable, Sendable {
    /// Nothing newer (same or older build in the feed).
    case upToDate
    /// A newer build that runs on this system.
    case available(UpdateFeed)
    /// A newer build that needs a newer macOS than this one.
    case requiresNewerSystem(UpdateFeed)

    /// The decision for `feed` given the running build. The build number is
    /// authoritative (it only ever grows); a feed whose marketing version
    /// goes backwards is refused as well, as a downgrade.
    public static func evaluate(_ feed: UpdateFeed, currentVersion: String, currentBuild: Int,
                                systemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion)
        -> UpdateDecision {
        guard feed.build > currentBuild else { return .upToDate }
        if let new = AppVersion(feed.version), let cur = AppVersion(currentVersion), new < cur {
            return .upToDate
        }
        if let min = feed.minimumSystemVersion.flatMap(AppVersion.init), AppVersion(systemVersion) < min {
            return .requiresNewerSystem(feed)
        }
        return .available(feed)
    }
}

// Self-updater core: fetch the appcast, decide, download, verify, stage.
//
// Deliberately small and synchronous. Every call blocks the calling thread,
// so the app runs it on a background queue and the self-test runs it inline.
// No Sparkle, no XPC service, no framework, and no URLSession: transfers run
// in a short-lived curl child process (see `Fetch`), so nothing (connections,
// caches, CFNetwork state) stays resident in Clacktile between daily checks.
//
// Trust chain for an update, in order:
//  1. the feed and the archive URL are HTTPS (test override aside), and
//     redirects may not leave HTTPS (curl --proto-redir =https);
//  2. the archive's size equals the feed's `length` (hard cap 200 MB);
//  3. its SHA-256 equals the feed's `sha256`;
//  4. its Ed25519 signature verifies against the public key compiled into
//     the app (UpdateConfig.publicKeyBase64) - the check that matters;
//  5. after unzipping (BundleInstaller): bundle id, version and build match,
//     `codesign --verify --deep --strict` passes, and if the running app is
//     signed with a real certificate, the new bundle satisfies the running
//     app's designated requirement.
// Only build numbers greater than the running one are accepted.

import CryptoKit
import Darwin
import Foundation

public enum UpdateError: Error, LocalizedError, Equatable {
    case insecureURL(String)
    case network(String)
    case httpStatus(Int)
    case invalidFeed(String)
    case notNewer
    case requiresNewerSystem(String)
    case archiveTooLarge
    case lengthMismatch(expected: Int, actual: Int)
    case checksumMismatch
    case badSignature
    case unpackFailed(String)
    case bundleInvalid(String)
    case wrongBundleIdentifier(String)
    case versionMismatch(String)
    case codeSignatureInvalid(String)
    case signerMismatch
    case notInstallable(String)
    case installFailed(String)

    public var errorDescription: String? {
        switch self {
        case .insecureURL(let u): return "Refusing a non-HTTPS update URL (\(u))."
        case .network(let m): return "Couldn’t reach the update server: \(m)"
        case .httpStatus(let code):
            return code == 404 ? "No release has been published yet (HTTP 404)." : "The update server answered HTTP \(code)."
        case .invalidFeed(let m): return "The update feed is invalid: \(m)."
        case .notNewer: return "The offered update is not newer than this version."
        case .requiresNewerSystem(let v): return "The update needs macOS \(v) or later."
        case .archiveTooLarge: return "The update download is larger than allowed."
        case .lengthMismatch(let e, let a): return "The download has the wrong size (\(a) bytes, expected \(e))."
        case .checksumMismatch: return "The download’s checksum doesn’t match the feed."
        case .badSignature: return "The download’s signature is not valid. It was not installed."
        case .unpackFailed(let m): return "Couldn’t unpack the update: \(m)"
        case .bundleInvalid(let m): return "The update is not a valid Clacktile app: \(m)"
        case .wrongBundleIdentifier(let id): return "The update is a different app (\(id))."
        case .versionMismatch(let m): return "The update’s version doesn’t match the feed (\(m))."
        case .codeSignatureInvalid(let m): return "The update’s code signature is not valid: \(m)"
        case .signerMismatch: return "The update is signed by a different developer than this copy of Clacktile."
        case .notInstallable(let m): return m
        case .installFailed(let m): return "Couldn’t install the update: \(m)"
        }
    }
}

/// Coarse progress for the menu's status line.
public enum UpdatePhase: Sendable {
    case downloading, verifying, unpacking
}

public final class Updater {
    public let config: UpdateConfig

    public init(config: UpdateConfig) {
        self.config = config
    }

    // MARK: Check

    public func fetchFeed() throws -> UpdateFeed {
        guard config.permits(config.feedURL) else { throw UpdateError.insecureURL(config.feedURL.absoluteString) }
        let data = try Fetch.data(from: config.feedURL, maxBytes: UpdateConfig.maxFeedBytes, config: config)
        return try UpdateFeed.parse(data)
    }

    public func check() throws -> UpdateDecision {
        let feed = try fetchFeed()
        return UpdateDecision.evaluate(feed, currentVersion: config.currentVersion, currentBuild: config.currentBuild)
    }

    // MARK: Download + verify + stage

    /// Downloads, verifies and unpacks `feed`'s archive. On success the new
    /// bundle sits in `<cache>/<version>/` ready for BundleInstaller.
    public func prepare(_ feed: UpdateFeed, progress: (UpdatePhase) -> Void = { _ in }) throws -> StagedUpdate {
        switch UpdateDecision.evaluate(feed, currentVersion: config.currentVersion, currentBuild: config.currentBuild) {
        case .upToDate: throw UpdateError.notNewer
        case .requiresNewerSystem(let f): throw UpdateError.requiresNewerSystem(f.minimumSystemVersion ?? "?")
        case .available: break
        }
        let workDir = try makeWorkDirectory(for: feed)
        do {
            progress(.downloading)
            let archive = try download(feed, into: workDir)
            progress(.verifying)
            try Self.verifyArchive(at: archive, feed: feed, publicKey: config.publicKey)
            progress(.unpacking)
            let staged = try BundleInstaller.stage(archive: archive, feed: feed, config: config, workDirectory: workDir)
            // The zip is no longer needed; the unpacked bundle is.
            try? FileManager.default.removeItem(at: archive)
            return staged
        } catch {
            try? FileManager.default.removeItem(at: workDir)
            throw error
        }
    }

    /// `<cache>/<version>/`, emptied first. The version string was validated
    /// as dotted digits, so it is safe as a path component.
    func makeWorkDirectory(for feed: UpdateFeed) throws -> URL {
        let dir = config.cacheDirectory.appendingPathComponent(feed.version, isDirectory: true)
        let fm = FileManager.default
        try? fm.removeItem(at: dir)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            throw UpdateError.installFailed("can’t create \(dir.path): \(error.localizedDescription)")
        }
        return dir
    }

    func download(_ feed: UpdateFeed, into dir: URL) throws -> URL {
        guard let url = feed.archiveURL, config.permits(url) else { throw UpdateError.insecureURL(feed.url) }
        let dest = dir.appendingPathComponent("Clacktile-\(feed.version).zip")
        try Fetch.file(from: url, to: dest, maxBytes: min(feed.length, UpdateConfig.maxArchiveBytes), config: config)
        return dest
    }

    /// Length, SHA-256 and Ed25519 over the archive bytes. The file is
    /// memory-mapped, so verifying does not copy it onto the heap.
    public static func verifyArchive(at url: URL, feed: UpdateFeed, publicKey: Data) throws {
        try autoreleasepool {
            let data: Data
            do {
                data = try Data(contentsOf: url, options: .alwaysMapped)
            } catch {
                throw UpdateError.unpackFailed("can’t read the download (\(error.localizedDescription))")
            }
            guard data.count == feed.length else {
                throw UpdateError.lengthMismatch(expected: feed.length, actual: data.count)
            }
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard digest == feed.sha256.lowercased() else { throw UpdateError.checksumMismatch }
            guard let signature = Data(base64Encoded: feed.ed25519),
                  let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey),
                  key.isValidSignature(signature, for: data) else {
                throw UpdateError.badSignature
            }
        }
    }

    /// Deletes every cached download (left over from a failed install, or
    /// the self-test). Cheap; the app calls it at launch.
    public static func clearCache(at dir: URL = UpdateConfig.defaultCacheDirectory) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for item in items where item.lastPathComponent != BundleInstaller.logFileName {
            try? fm.removeItem(at: item)
        }
    }
}

// MARK: - Fetching

/// Transfers run in a short-lived /usr/bin/curl process, not in URLSession.
/// Measured on macOS 27 (M4): the first URLSession request in a process
/// costs ~0.8 MB that is never given back, and every further session - even
/// an ephemeral one invalidated right after its request - leaves ~25 KB
/// behind in CFNetwork. A child process keeps Clacktile's own footprint
/// exactly flat: whatever the transfer needs is freed when curl exits.
/// The system curl validates TLS against the system trust store
/// (SecureTransport), ignores ~/.curlrc (-q) and runs with an empty
/// environment.
enum Fetch {
    static let curl = "/usr/bin/curl"

    static func data(from url: URL, maxBytes: Int, config: UpdateConfig) throws -> Data {
        if url.isFileURL {
            return try readLocal(url, maxBytes: maxBytes)
        }
        let fm = FileManager.default
        try? fm.createDirectory(at: config.cacheDirectory, withIntermediateDirectories: true)
        let tmp = config.cacheDirectory.appendingPathComponent(".feed-\(getpid())-\(UInt32.random(in: 0...UInt32.max)).json")
        defer { try? fm.removeItem(at: tmp) }
        try transfer(url, to: tmp, maxBytes: maxBytes, config: config)
        return try readLocal(tmp, maxBytes: maxBytes)
    }

    static func file(from url: URL, to dest: URL, maxBytes: Int, config: UpdateConfig) throws {
        if url.isFileURL {
            let data = try readLocal(url, maxBytes: maxBytes)
            do { try data.write(to: dest) } catch {
                throw UpdateError.installFailed("can’t write \(dest.lastPathComponent): \(error.localizedDescription)")
            }
            return
        }
        try transfer(url, to: dest, maxBytes: maxBytes, config: config)
    }

    private static func readLocal(_ url: URL, maxBytes: Int) throws -> Data {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? nil
        guard let size else { throw UpdateError.network("\(url.path) not found") }
        guard size <= maxBytes else { throw UpdateError.archiveTooLarge }
        do {
            return try Data(contentsOf: url)
        } catch {
            throw UpdateError.network(error.localizedDescription)
        }
    }

    /// One GET into `dest`. Redirects (GitHub sends release assets to its
    /// CDN) are followed only over the allowed protocols.
    private static func transfer(_ url: URL, to dest: URL, maxBytes: Int, config: UpdateConfig) throws {
        guard config.permits(url) else { throw UpdateError.insecureURL(url.absoluteString) }
        let protocols = config.allowsTestURLs ? "=https,http" : "=https"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: curl)
        p.arguments = [
            "-q",                                   // must come first: ignore ~/.curlrc
            "--silent", "--show-error",
            "--location", "--max-redirs", "5",
            "--proto", protocols, "--proto-redir", protocols,
            "--connect-timeout", "30", "--max-time", "600",
            "--max-filesize", String(maxBytes),
            "--user-agent", config.userAgent,
            "--output", dest.path,
            "--write-out", "%{http_code}",
            url.absoluteString,
        ]
        p.environment = [:]
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        do {
            try p.run()
        } catch {
            throw UpdateError.network("couldn’t run curl (\(error.localizedDescription))")
        }
        // Both outputs are a few bytes (a status code, one error line), far
        // below the pipe buffer, so reading them in turn cannot deadlock.
        let codeText = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let message = String(decoding: err.fileHandleForReading.readDataToEndOfFile().prefix(500), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        p.waitUntilExit()
        let status = Int(codeText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        let removeDest = { try? FileManager.default.removeItem(at: dest) }
        switch p.terminationStatus {
        case 0:
            guard (200..<300).contains(status) else {
                removeDest()
                throw UpdateError.httpStatus(status)
            }
        case 63:
            removeDest()
            throw UpdateError.archiveTooLarge
        case 1:
            removeDest()
            throw UpdateError.insecureURL("redirect to a disallowed protocol")
        default:
            removeDest()
            throw UpdateError.network(message.isEmpty ? "curl exited \(p.terminationStatus)" : message)
        }
    }
}

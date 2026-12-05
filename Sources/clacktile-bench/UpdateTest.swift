// clacktile-bench --update-test: the self-updater end to end, headless.
//
// Builds throwaway app bundles (a copy of /usr/bin/true as the executable,
// ad-hoc signed as dev.clacktile.Clacktile), zips and signs them with a key
// pair generated in-process (never the real release key), serves them over
// file:// and over `python3 -m http.server` on 127.0.0.1, and runs the real
// Updater / BundleInstaller code against them - including the detached
// helper swapping a fake installed app while a `sleep` process stands in for
// the running Clacktile. Nothing outside a temp folder is touched, nothing is
// launched through LaunchServices, and no audio is played.

import CryptoKit
import Darwin
import Foundation
import ClacktileCore

func updateTest() {
    section("update-test: feed, verification, staging and the install helper")
    let fm = FileManager.default
    let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("clacktile-update-test-\(getpid())", isDirectory: true)
    try? fm.removeItem(at: root)
    defer { try? fm.removeItem(at: root) }
    do {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    } catch {
        check(false, "create temp dir: \(error.localizedDescription)")
        return
    }

    let key = Curve25519.Signing.PrivateKey()
    let otherKey = Curve25519.Signing.PrivateKey()
    let pub = key.publicKey.rawRepresentation
    let serve = root.appendingPathComponent("serve", isDirectory: true)
    let build = root.appendingPathComponent("build", isDirectory: true)
    let cache = root.appendingPathComponent("cache", isDirectory: true)
    for d in [serve, build, cache] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }

    // MARK: Pure logic

    check(AppVersion("1.0") == AppVersion("1.0.0") && AppVersion("1.0.10")! > AppVersion("1.0.9")!
          && AppVersion("../1") == nil && AppVersion("1.a") == nil && AppVersion("") == nil,
          "AppVersion parses dotted digits and compares numerically")

    func feed(version: String = "1.0.1", build: Int = 11, min: String? = "13.0",
              url: String = "https://example.invalid/Clacktile.zip", length: Int = 1, sha: String = String(repeating: "0", count: 64),
              sig: String = Data(count: 64).base64EncodedString()) -> UpdateFeed {
        UpdateFeed(version: version, build: build, minimumSystemVersion: min, url: url, length: length,
                   sha256: sha, ed25519: sig, notes: "Test notes", publishedAt: "2026-12-06T00:00:00Z")
    }
    let sample = feed()
    let roundTrip = (try? sample.encoded()).flatMap { try? UpdateFeed.parse($0) }
    check(roundTrip == sample, "feed encodes and parses back identically")
    let parsed = try? UpdateFeed.parse(Data("""
        {"version":"1.0.1","build":12,"minimumSystemVersion":"13.0",
         "url":"https://github.com/tirthjivani/clacktile/releases/download/v1.0.1/Clacktile-1.0.1.zip",
         "length":123456,"sha256":"\(String(repeating: "ab", count: 32))",
         "ed25519":"\(Data(count: 64).base64EncodedString())","notes":"n","publishedAt":"p"}
        """.utf8))
    check(parsed?.build == 12 && parsed?.length == 123456, "documented appcast schema parses")
    var rejected = 0
    let bad: [UpdateFeed] = [feed(version: "../../etc"), feed(build: 0), feed(min: "x"), feed(length: 0),
                             feed(sha: "zz"), feed(sig: "AAAA"), feed(url: "not a url")]
    for f in bad where (try? f.validate()) == nil { rejected += 1 }
    check(rejected == bad.count && (try? UpdateFeed.parse(Data("{]".utf8))) == nil,
          "malformed feeds are rejected (\(rejected)/\(bad.count) + bad JSON)")

    let os = OperatingSystemVersion(majorVersion: 14, minorVersion: 0, patchVersion: 0)
    func decide(_ f: UpdateFeed) -> UpdateDecision {
        UpdateDecision.evaluate(f, currentVersion: "1.0.0", currentBuild: 10, systemVersion: os)
    }
    check(decide(feed(build: 11)) == .available(feed(build: 11)), "newer build -> available")
    check(decide(feed(version: "1.0.0", build: 10)) == .upToDate, "equal build -> up to date")
    check(decide(feed(version: "0.9.0", build: 9)) == .upToDate, "older build -> up to date (no downgrade)")
    check(decide(feed(version: "0.9.0", build: 11)) == .upToDate, "newer build with lower version -> refused")
    check(decide(feed(min: "99.0")) == .requiresNewerSystem(feed(min: "99.0")), "minimumSystemVersion is honoured")

    func config(feedURL: URL, testURLs: Bool = true, build: Int = 10,
                policy: UpdateConfig.SignerPolicy = .validOnly, cacheDir: URL? = nil) -> UpdateConfig {
        UpdateConfig(feedURL: feedURL, publicKey: pub, currentVersion: "1.0.0", currentBuild: build,
                     allowsTestURLs: testURLs, cacheDirectory: cacheDir ?? cache, signerPolicy: policy)
    }
    let strict = config(feedURL: UpdateConfig.defaultFeedURL, testURLs: false)
    let loose = config(feedURL: UpdateConfig.defaultFeedURL, testURLs: true)
    let u = { (s: String) in URL(string: s)! }
    check(strict.permits(u("https://github.com/x")) && !strict.permits(u("http://github.com/x"))
          && !strict.permits(u("file:///tmp/x")) && !strict.permits(u("http://127.0.0.1:8000/x")),
          "without the override only https:// is allowed")
    check(loose.permits(u("file:///tmp/x")) && loose.permits(u("http://127.0.0.1:8000/x"))
          && !loose.permits(u("http://example.com/x")) && !loose.permits(u("ftp://127.0.0.1/x")),
          "with the override file:// and http://127.0.0.1 are allowed, other http is not")
    check(UpdateConfig.defaultFeedURL.absoluteString
          == "https://github.com/tirthjivani/clacktile/releases/latest/download/appcast.json"
          && Data(base64Encoded: UpdateConfig.publicKeyBase64)?.count == 32
          && (try? Curve25519.Signing.PublicKey(rawRepresentation: Data(base64Encoded: UpdateConfig.publicKeyBase64) ?? Data())) != nil,
          "compiled-in feed URL and Ed25519 public key are well formed")

    let defaultsSuite = "clacktile-update-test-\(getpid())"
    if let d = UserDefaults(suiteName: defaultsSuite) {
        d.set("file:///tmp/appcast.json", forKey: UpdateConfig.feedURLDefaultsKey)
        let c = UpdateConfig.forRunningApp(defaults: d)
        d.removePersistentDomain(forName: defaultsSuite)
        let c2 = UpdateConfig.forRunningApp(defaults: d)
        check(c.feedURL.absoluteString == "file:///tmp/appcast.json" && c.allowsTestURLs
              && c2.feedURL == UpdateConfig.defaultFeedURL && !c2.allowsTestURLs,
              "UpdateFeedURL default overrides the feed and enables test URLs")
    }

    let installProblems = [
        BundleInstaller.installProblem(target: URL(fileURLWithPath: "/private/var/folders/xy/AppTranslocation/1234/d/Clacktile.app")),
        BundleInstaller.installProblem(target: URL(fileURLWithPath: "/usr/local/bin/Clacktile")),
    ]
    let locked = root.appendingPathComponent("locked", isDirectory: true)
    try? fm.createDirectory(at: locked.appendingPathComponent("Clacktile.app"), withIntermediateDirectories: true)
    try? fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
    let lockedProblem = BundleInstaller.installProblem(target: locked.appendingPathComponent("Clacktile.app"))
    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
    check(installProblems.allSatisfy { $0 != nil } && lockedProblem != nil,
          "translocated, bare-binary and read-only locations are refused before downloading")

    // MARK: Fixtures

    var fixtureFailure: String?
    func makeBundle(_ name: String, id: String = UpdateConfig.bundleIdentifier, version: String, build: Int,
                    extra: [String: Any] = [:]) -> URL? {
        let app = build_(name)
        let macos = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        do {
            try fm.createDirectory(at: macos, withIntermediateDirectories: true)
            try fm.copyItem(atPath: "/usr/bin/true", toPath: macos.appendingPathComponent("Clacktile").path)
            let info: [String: Any] = [
                "CFBundleIdentifier": id, "CFBundleExecutable": "Clacktile", "CFBundleName": "Clacktile",
                "CFBundlePackageType": "APPL", "CFBundleShortVersionString": version,
                "CFBundleVersion": String(build), "LSMinimumSystemVersion": "13.0",
            ].merging(extra) { a, _ in a }
            let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try data.write(to: app.appendingPathComponent("Contents/Info.plist"))
        } catch {
            fixtureFailure = "bundle \(name): \(error.localizedDescription)"
            return nil
        }
        let sign = shell("/usr/bin/codesign", ["--force", "--sign", "-", "--identifier", id, app.path])
        if sign.status != 0 { fixtureFailure = "codesign \(name): \(sign.output)"; return nil }
        return app
    }
    func build_(_ name: String) -> URL {
        build.appendingPathComponent(name, isDirectory: true).appendingPathComponent("Clacktile.app", isDirectory: true)
    }
    /// Zips `app` like release.sh does and returns (zip, feed) signed with `signer`.
    func publish(_ app: URL, as zipName: String, version: String, build: Int,
                 signer: Curve25519.Signing.PrivateKey) -> (URL, UpdateFeed)? {
        let zip = serve.appendingPathComponent(zipName)
        try? fm.removeItem(at: zip)
        let z = shell("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", app.path, zip.path])
        guard z.status == 0, let data = try? Data(contentsOf: zip), let sig = try? signer.signature(for: data) else {
            fixtureFailure = "zip \(zipName): \(z.output)"
            return nil
        }
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let f = UpdateFeed(version: version, build: build, minimumSystemVersion: "13.0", url: zip.absoluteString,
                           length: data.count, sha256: sha, ed25519: sig.base64EncodedString(),
                           notes: "Test release", publishedAt: "2026-12-06T00:00:00Z")
        return (zip, f)
    }

    guard let good = makeBundle("good", version: "1.0.1", build: 11),
          let wrongID = makeBundle("wrong-id", id: "com.example.NotClacktile", version: "1.0.1", build: 11),
          let wrongBuild = makeBundle("wrong-build", version: "1.0.1", build: 12),
          let tampered = makeBundle("tampered", version: "1.0.1", build: 11),
          let other = makeBundle("other-signer", version: "1.0.1", build: 11, extra: ["KCSigner": "other"]),
          let installed = makeBundle("installed", version: "1.0.0", build: 10) else {
        check(false, "fixtures: \(fixtureFailure ?? "?")")
        return
    }
    _ = other
    // Modify a sealed file after signing (same id/version/build, one extra
    // key): only `codesign --verify` can notice.
    if var info = try? BundleInstaller.readInfo(tampered) {
        info["Tampered"] = true
        if let d = try? PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0) {
            try? d.write(to: tampered.appendingPathComponent("Contents/Info.plist"))
        }
    }

    guard let (_, goodFeed) = publish(good, as: "Clacktile-1.0.1.zip", version: "1.0.1", build: 11, signer: key),
          let (_, badSigFeed) = publish(good, as: "badsig.zip", version: "1.0.1", build: 11, signer: otherKey),
          let (_, wrongIDFeed) = publish(wrongID, as: "wrongid.zip", version: "1.0.1", build: 11, signer: key),
          let (_, wrongBuildFeed) = publish(wrongBuild, as: "wrongbuild.zip", version: "1.0.1", build: 11, signer: key),
          let (_, tamperedFeed) = publish(tampered, as: "tampered.zip", version: "1.0.1", build: 11, signer: key) else {
        check(false, "fixtures: \(fixtureFailure ?? "?")")
        return
    }
    let feedFile = serve.appendingPathComponent("appcast.json")
    do {
        try goodFeed.encoded().write(to: feedFile)
    } catch {
        check(false, "write appcast: \(error.localizedDescription)")
        return
    }

    // MARK: file:// feed + verification

    let fileConfig = config(feedURL: feedFile)
    let updater = Updater(config: fileConfig)
    let decision = try? updater.check()
    check(decision == .available(goodFeed), "file:// appcast fetched, newer build offered")
    do {
        _ = try Updater(config: config(feedURL: feedFile, testURLs: false)).check()
        check(false, "file:// feed refused without the test override")
    } catch {
        check(error as? UpdateError == .insecureURL(feedFile.absoluteString), "file:// feed refused without the test override")
    }
    check((try? Updater(config: config(feedURL: feedFile, build: 11)).check()) == .upToDate,
          "same build installed -> up to date")

    func expectFailure(_ f: UpdateFeed, cfg: UpdateConfig = fileConfig, _ what: String,
                       _ matches: (UpdateError) -> Bool) {
        do {
            _ = try Updater(config: cfg).prepare(f)
            check(false, "\(what): was accepted")
        } catch {
            let e = error as? UpdateError
            check(e.map(matches) ?? false, "\(what) -> \(e?.errorDescription ?? "\(error)")")
        }
    }
    expectFailure(badSigFeed, "signature from another key rejected") { $0 == .badSignature }
    var shaFeed = goodFeed
    shaFeed.sha256 = String(repeating: "1", count: 64)
    expectFailure(shaFeed, "wrong sha256 rejected") { $0 == .checksumMismatch }
    var lenFeed = goodFeed
    lenFeed.length += 1
    expectFailure(lenFeed, "wrong length rejected") { if case .lengthMismatch = $0 { return true }; return false }
    var forgedSig = goodFeed
    forgedSig.ed25519 = badSigFeed.ed25519
    expectFailure(forgedSig, "valid zip + someone else's signature rejected") { $0 == .badSignature }
    expectFailure(wrongIDFeed, "signed zip with a different bundle id rejected") {
        $0 == .wrongBundleIdentifier("com.example.NotClacktile")
    }
    expectFailure(wrongBuildFeed, "bundle build differing from the feed rejected") {
        if case .versionMismatch = $0 { return true }; return false
    }
    expectFailure(tamperedFeed, "bundle modified after code signing rejected") {
        if case .codeSignatureInvalid = $0 { return true }; return false
    }
    expectFailure(goodFeed, cfg: config(feedURL: feedFile, policy: .matchBundle(build_("other-signer"))),
                  "bundle not matching the required signer rejected") { $0 == .signerMismatch }
    expectFailure(goodFeed, cfg: config(feedURL: feedFile, build: 11), "re-install of the same build refused") {
        $0 == .notNewer
    }
    var httpURLFeed = goodFeed
    httpURLFeed.url = "http://example.com/Clacktile-1.0.1.zip"
    expectFailure(httpURLFeed, "plain-http archive URL refused") { if case .insecureURL = $0 { return true }; return false }
    let leftovers = (try? fm.contentsOfDirectory(atPath: cache.path)) ?? []
    check(leftovers.isEmpty, "failed attempts leave nothing in the cache (\(leftovers))")

    var staged: StagedUpdate?
    var phases: [UpdatePhase] = []
    do {
        staged = try Updater(config: config(feedURL: feedFile, policy: .matchBundle(good)))
            .prepare(goodFeed) { phases.append($0) }
        let info = try BundleInstaller.readInfo(staged!.bundleURL)
        check(info["CFBundleVersion"] as? String == "11" && phases.count == 3
              && !fm.fileExists(atPath: staged!.workDirectory.appendingPathComponent("Clacktile-1.0.1.zip").path),
              "good update downloaded, verified, unpacked and signer-matched (zip removed after staging)")
    } catch {
        check(false, "good update staged: \(error.localizedDescription)")
    }

    // MARK: http://127.0.0.1 via URLSession

    if let server = HTTPServer(directory: serve) {
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.port)/"
        var httpFeed = goodFeed
        httpFeed.url = base + "Clacktile-1.0.1.zip"
        try? httpFeed.encoded().write(to: serve.appendingPathComponent("appcast-http.json"))
        let httpConfig = config(feedURL: URL(string: base + "appcast-http.json")!,
                                cacheDir: root.appendingPathComponent("cache-http", isDirectory: true))
        do {
            let d = try Updater(config: httpConfig).check()
            guard case .available(let f) = d else { throw UpdateError.notNewer }
            let s = try Updater(config: httpConfig).prepare(f)
            check(s.build == 11, "http://127.0.0.1 appcast + download through curl (test override)")
            try? fm.removeItem(at: s.workDirectory)
        } catch {
            check(false, "http://127.0.0.1 update: \(error.localizedDescription)")
        }
        do {
            _ = try Updater(config: config(feedURL: URL(string: base + "missing.json")!)).check()
            check(false, "HTTP 404 reported")
        } catch {
            check(error as? UpdateError == .httpStatus(404), "HTTP 404 reported as an error")
        }
        // Repeated checks must not grow the footprint (each one is a curl child process).
        for _ in 0..<10 { autoreleasepool { _ = try? Updater(config: httpConfig).check() } }
        let before = physFootprint()
        for _ in 0..<40 { autoreleasepool { _ = try? Updater(config: httpConfig).check() } }
        let after = physFootprint()
        check(Int64(after) - Int64(before) <= 64 * 1024,
              "40 more update checks: footprint \(kbDelta(before, after)) (<= 64 KB)")
    } else {
        print("  skip  http://127.0.0.1 tests (python3 http.server unavailable)")
    }

    // MARK: Install helper swap

    guard let staged else { return }
    let syntax = shell("/bin/sh", ["-n", "-c", BundleInstaller.helperScript])
    check(syntax.status == 0, "helper script passes sh -n")

    let installDir = build_("installed").deletingLastPathComponent()
    let target = installDir.appendingPathComponent("Clacktile.app")
    check(target.path == installed.path, "fake installed app at \(target.path)")
    _ = shell("/usr/bin/xattr", ["-w", "com.apple.quarantine", "0081;00000000;clacktile-test;", staged.bundleURL.path])
    let marker = root.appendingPathComponent("relaunched.txt")
    let relauncher = root.appendingPathComponent("relaunch.sh")
    try? "#!/bin/sh\nprintf '%s\\n' \"$1\" >> \"$(dirname \"$0\")/relaunched.txt\"\n"
        .write(to: relauncher, atomically: true, encoding: .utf8)
    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: relauncher.path)

    let standIn = Process()
    standIn.executableURL = URL(fileURLWithPath: "/bin/sleep")
    standIn.arguments = ["30"]
    do {
        try standIn.run()
        let plan = try BundleInstaller.prepareInstall(staged, target: target, cacheDirectory: cache)
        check(fm.fileExists(atPath: plan.staged.path) && plan.staged.deletingLastPathComponent() == installDir,
              "new bundle copied beside the installed one before quitting")
        let helper = try BundleInstaller.launchHelper(plan, waitingFor: standIn.processIdentifier,
                                                      relauncher: relauncher.path)
        usleep(400_000)
        let stillOld = (try? BundleInstaller.readInfo(target))?["CFBundleVersion"] as? String
        check(stillOld == "10" && waitpid(helper, nil, WNOHANG) == 0, "helper waits while the app (stand-in pid) is running")
        standIn.terminate()
        standIn.waitUntilExit()
        var waited = 0
        while waitpid(helper, nil, WNOHANG) == 0, waited < 100 {
            usleep(100_000)
            waited += 1
        }
        let newBuild = (try? BundleInstaller.readInfo(target))?["CFBundleVersion"] as? String
        let relaunched = (try? String(contentsOf: marker, encoding: .utf8)) ?? ""
        let quarantine = shell("/usr/bin/xattr", ["-p", "com.apple.quarantine", target.path])
        let verify = shell("/usr/bin/codesign", ["--verify", "--deep", "--strict", target.path])
        let log = (try? String(contentsOf: plan.log, encoding: .utf8)) ?? ""
        check(newBuild == "11", "helper swapped the new build into the exact installed path")
        check(relaunched.trimmingCharacters(in: .whitespacesAndNewlines) == target.path, "helper relaunched the installed path")
        check(quarantine.status != 0 && verify.status == 0, "quarantine removed, swapped bundle still verifies")
        check(!fm.fileExists(atPath: plan.backup.path) && !fm.fileExists(atPath: plan.staged.path)
              && !fm.fileExists(atPath: plan.cleanup.path), "old bundle and update cache deleted")
        check(log.contains("installed \(target.path)"), "helper logged the install")
    } catch {
        check(false, "install helper: \(error.localizedDescription)")
        if standIn.isRunning { standIn.terminate() }
    }

    // Rollback: the new bundle vanishes before the swap -> old app restored + relaunched.
    try? fm.removeItem(at: marker)
    do {
        let rbStaged = try Updater(config: config(feedURL: feedFile)).prepare(goodFeed)
        let rbTarget = makeBundle("rollback", version: "1.0.0", build: 10)!
        let plan = try BundleInstaller.prepareInstall(rbStaged, target: rbTarget, cacheDirectory: cache)
        try fm.removeItem(at: plan.staged)
        let helper = try BundleInstaller.launchHelper(plan, waitingFor: 999_999, relauncher: relauncher.path)
        var waited = 0
        while waitpid(helper, nil, WNOHANG) == 0, waited < 100 { usleep(100_000); waited += 1 }
        let build = (try? BundleInstaller.readInfo(rbTarget))?["CFBundleVersion"] as? String
        let relaunched = (try? String(contentsOf: marker, encoding: .utf8)) ?? ""
        check(build == "10" && relaunched.contains(rbTarget.path) && !fm.fileExists(atPath: plan.backup.path),
              "failed swap restores and relaunches the old version")
    } catch {
        check(false, "rollback: \(error.localizedDescription)")
    }

    Updater.clearCache(at: cache)
    let remaining = ((try? fm.contentsOfDirectory(atPath: cache.path)) ?? []).filter { $0 != BundleInstaller.logFileName }
    check(remaining.isEmpty, "clearCache empties the update cache")

    releaseArtifactTest(scratch: root)
    settingsTest()
}

/// If scripts/release.sh (or --dry-run) left build/appcast.json and its zip
/// in the current directory, check them exactly as an installed copy would:
/// the real compiled-in public key, then unzip and inspect the real app.
func releaseArtifactTest(scratch: URL) {
    let fm = FileManager.default
    let buildDir = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("build")
    let appcast = buildDir.appendingPathComponent("appcast.json")
    guard let data = try? Data(contentsOf: appcast), let feed = try? UpdateFeed.parse(data) else {
        print("  skip  release artifacts (no build/appcast.json; run scripts/release.sh <v> --dry-run first)")
        return
    }
    let zip = buildDir.appendingPathComponent("Clacktile-\(feed.version).zip")
    let realKey = Data(base64Encoded: UpdateConfig.publicKeyBase64) ?? Data()
    do {
        try Updater.verifyArchive(at: zip, feed: feed, publicKey: realKey)
        let config = UpdateConfig(feedURL: appcast, publicKey: realKey, currentVersion: "0.0.1",
                                  currentBuild: feed.build - 1, allowsTestURLs: true,
                                  cacheDirectory: scratch.appendingPathComponent("release-cache"),
                                  signerPolicy: .matchRunningAppIfSigned)
        let work = scratch.appendingPathComponent("release-cache/\(feed.version)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        let staged = try BundleInstaller.stage(archive: zip, feed: feed, config: config, workDirectory: work)
        check(staged.build == feed.build,
              "build/Clacktile-\(feed.version).zip (build \(feed.build)) verifies with the compiled-in release key and stages")
    } catch {
        check(false, "release artifacts in build/: \(error.localizedDescription)")
    }
}

/// The simplified settings: tuned defaults, hidden overrides, migrations.
/// Uses a throwaway defaults suite, never the app's own domain.
func settingsTest() {
    section("update-test: settings (tuned defaults, hidden overrides, migration)")
    let suite = "clacktile-settings-test-\(getpid())"
    guard let d = UserDefaults(suiteName: suite) else { check(false, "defaults suite"); return }
    defer { d.removePersistentDomain(forName: suite) }

    let fresh = Settings(defaults: d)
    let v = fresh.voicing
    check(v.stereoWidth == 0.5 && v.pitchVariation == 0.5 && v.volumeVariation == 0.5 && v.keyUpSounds
          && !fresh.playOnRepeat && fresh.bufferFrames == 64 && fresh.enabled
          && fresh.source == .builtIn(BuiltInProfiles.defaultID) && !fresh.hasRequestedInputPermission,
          "fresh install: tuned defaults, sounds on, default preset '\(BuiltInProfiles.defaultID)'")

    // A schema-1 install: values written by the removed Sound/Latency menus
    // and a preset id this build no longer has.
    d.removePersistentDomain(forName: suite)
    d.set(0.9 as Float, forKey: Settings.Key.stereoWidth)
    d.set(true, forKey: Settings.Key.playOnRepeat)
    d.set(512, forKey: Settings.Key.bufferFrames)
    d.set("builtin:no-longer-exists", forKey: Settings.Key.source)
    let migrated = Settings(defaults: d)
    check(migrated.voicing.stereoWidth == 0.5 && !migrated.playOnRepeat && migrated.bufferFrames == 64,
          "upgrade from the old menus resets their values to the tuned defaults")
    check(migrated.source == .builtIn(BuiltInProfiles.defaultID)
          && d.string(forKey: Settings.Key.source) == SoundSource.builtIn(BuiltInProfiles.defaultID).storageKey,
          "a stored preset that no longer exists migrates to the default preset")

    // Power-user overrides after the migration survive relaunches.
    d.set(0.8 as Float, forKey: Settings.Key.stereoWidth)
    d.set(128, forKey: Settings.Key.bufferFrames)
    let relaunched = Settings(defaults: d)
    check(relaunched.voicing.stereoWidth == 0.8 && relaunched.bufferFrames == 128,
          "hidden `defaults write` overrides are honoured and kept")
    d.set(100, forKey: Settings.Key.bufferFrames)
    check(Settings(defaults: d).bufferFrames == 64, "invalid hidden buffer size falls back to 64")
    if let other = BuiltInProfiles.all.last {
        relaunched.source = .builtIn(other.id)
        check(Settings(defaults: d).source == .builtIn(other.id), "a valid preset choice persists")
    }
    relaunched.source = .pack("pack:Some Pack")
    check(Settings(defaults: d).source == .pack("pack:Some Pack"), "a pack choice persists (checked at load time)")
}

@discardableResult
func shell(_ tool: String, _ args: [String]) -> (status: Int32, output: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return (-1, error.localizedDescription) }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
}

/// `python3 -m http.server` on 127.0.0.1 with an OS-assigned port.
final class HTTPServer {
    let port: Int
    private let process: Process

    init?(directory: URL) {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")
                || FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/python3") else { return nil }
        let python = FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/python3")
            ? "/opt/homebrew/bin/python3" : "/usr/bin/python3"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: python)
        // -I: isolated (ignores the cwd and PYTHON* env); port 0 = any free port.
        p.arguments = ["-I", "-u", "-m", "http.server", "0", "--bind", "127.0.0.1", "--directory", directory.path]
        p.currentDirectoryURL = directory.deletingLastPathComponent()
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        // "Serving HTTP on 127.0.0.1 port 54321 (http://127.0.0.1:54321/) ..."
        var text = ""
        let deadline = Date().addingTimeInterval(10)
        var found: Int?
        while found == nil, Date() < deadline {
            let chunk = out.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            text += String(decoding: chunk, as: UTF8.self)
            if let r = text.range(of: #"port (\d+)"#, options: .regularExpression) {
                found = Int(text[r].dropFirst(5))
            }
        }
        guard let found else { p.terminate(); return nil }
        port = found
        process = p
    }

    func stop() {
        process.terminate()
        process.waitUntilExit()
    }
}

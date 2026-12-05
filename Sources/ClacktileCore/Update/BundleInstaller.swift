// Unpacks a verified update, checks the bundle inside, and swaps it in for
// the running app through a tiny detached shell helper.
//
// Install sequence (app side, while still running):
//   1. installProblem(target:)  - refuse translocated / read-only locations
//      up front, with a message the user can act on;
//   2. prepareInstall(...)      - copy the new bundle next to the installed
//      one (same directory, so the final swap is a same-volume rename) and
//      write the helper script into the update cache;
//   3. launchHelper(...)        - spawn /bin/sh in its own session; the app
//      then terminates.
// Helper side (after our PID is gone): rename old bundle aside, rename new
// bundle into the exact old path, strip quarantine, relaunch, delete the old
// bundle and the cache. If either rename fails it puts the old bundle back
// and relaunches that, so a failed update never leaves the user with no app.

import Darwin
import Foundation
import Security

public struct StagedUpdate: Sendable {
    /// The unpacked, fully checked new bundle (inside `workDirectory`).
    public let bundleURL: URL
    public let version: String
    public let build: Int
    /// `<cache>/<version>/`; deleted by the helper after a successful swap.
    public let workDirectory: URL
}

public struct InstallPlan: Sendable {
    public let target: URL         // the installed bundle being replaced
    public let staged: URL         // the new bundle, already beside `target`
    public let backup: URL         // where the old bundle is parked during the swap
    public let script: URL         // the helper
    public let cleanup: URL        // deleted after success (the version's cache folder)
    public let log: URL
}

public enum BundleInstaller {
    public static let logFileName = "install.log"

    // MARK: - Staging (unzip + checks)

    /// Unzips `archive` into `workDirectory/unpacked` and runs every bundle
    /// check. Throws on the first failure.
    public static func stage(archive: URL, feed: UpdateFeed, config: UpdateConfig,
                             workDirectory: URL) throws -> StagedUpdate {
        let unpackDir = workDirectory.appendingPathComponent("unpacked", isDirectory: true)
        try? FileManager.default.removeItem(at: unpackDir)
        try FileManager.default.createDirectory(at: unpackDir, withIntermediateDirectories: true)

        let ditto = run("/usr/bin/ditto", ["-x", "-k", archive.path, unpackDir.path])
        guard ditto.status == 0 else { throw UpdateError.unpackFailed(ditto.output.isEmpty ? "ditto failed" : ditto.output) }

        let bundle = try findSingleApp(in: unpackDir)
        try checkInfo(of: bundle, feed: feed, bundleIdentifier: config.bundleIdentifier)
        try verifyCodeSignature(bundle)
        try checkSigner(of: bundle, policy: config.signerPolicy)
        return StagedUpdate(bundleURL: bundle, version: feed.version, build: feed.build, workDirectory: workDirectory)
    }

    /// Exactly one real (non-symlink) `.app` directory at the top level.
    static func findSingleApp(in dir: URL) throws -> URL {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey]))
            ?? []
        let apps = items.filter { $0.pathExtension == "app" && !$0.lastPathComponent.hasPrefix(".") }
        guard apps.count == 1, let app = apps.first else {
            throw UpdateError.bundleInvalid(apps.isEmpty ? "no .app in the archive" : "more than one .app in the archive")
        }
        let values = try? app.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard values?.isSymbolicLink != true, values?.isDirectory == true else {
            throw UpdateError.bundleInvalid("the .app is not a directory")
        }
        return app
    }

    /// Reads Info.plist directly (Bundle(url:) caches instances for the life
    /// of the process) and compares it with the feed.
    static func checkInfo(of bundle: URL, feed: UpdateFeed, bundleIdentifier: String) throws {
        let info = try readInfo(bundle)
        let id = info["CFBundleIdentifier"] as? String ?? "?"
        guard id == bundleIdentifier else { throw UpdateError.wrongBundleIdentifier(id) }
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        guard version == feed.version, Int(build) == feed.build else {
            throw UpdateError.versionMismatch("bundle \(version) (\(build)), feed \(feed.version) (\(feed.build))")
        }
        guard let exe = info["CFBundleExecutable"] as? String, !exe.contains("/"),
              FileManager.default.isExecutableFile(atPath: bundle.appendingPathComponent("Contents/MacOS/\(exe)").path) else {
            throw UpdateError.bundleInvalid("missing executable")
        }
    }

    public static func readInfo(_ bundle: URL) throws -> [String: Any] {
        let plist = bundle.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw UpdateError.bundleInvalid("unreadable Info.plist")
        }
        return info
    }

    /// `codesign --verify --deep --strict`: every byte of the bundle is
    /// covered by its signature (ad-hoc included).
    static func verifyCodeSignature(_ bundle: URL) throws {
        let r = run("/usr/bin/codesign", ["--verify", "--deep", "--strict", bundle.path])
        guard r.status == 0 else {
            throw UpdateError.codeSignatureInvalid(r.output.isEmpty ? "codesign exited \(r.status)" : r.output)
        }
    }

    // MARK: - Signer identity

    static func checkSigner(of bundle: URL, policy: UpdateConfig.SignerPolicy) throws {
        let requirement: SecRequirement?
        switch policy {
        case .validOnly:
            return
        case .matchRunningAppIfSigned:
            requirement = runningAppRequirementIfCertificateSigned()
        case .matchBundle(let reference):
            requirement = designatedRequirement(ofBundle: reference)
            if requirement == nil { throw UpdateError.codeSignatureInvalid("reference bundle has no requirement") }
        }
        guard let requirement else { return }   // ad-hoc running app: nothing stable to compare
        guard satisfies(bundle, requirement) else { throw UpdateError.signerMismatch }
    }

    /// The running app's designated requirement, or nil when this process is
    /// ad-hoc signed or unsigned (no certificate, so no identity to pin).
    public static func runningAppRequirementIfCertificateSigned() -> SecRequirement? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        guard isCertificateSigned(staticCode) else { return nil }
        var req: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(staticCode, [], &req) == errSecSuccess else { return nil }
        return req
    }

    /// Short description of how this process is signed, for diagnostics.
    public static func runningAppSigningSummary() -> String {
        var code: SecCode?
        var staticCode: SecStaticCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return "unsigned" }
        return isCertificateSigned(staticCode) ? "certificate" : "ad-hoc"
    }

    static func designatedRequirement(ofBundle url: URL) -> SecRequirement? {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var req: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(staticCode, [], &req) == errSecSuccess else { return nil }
        return req
    }

    static func isCertificateSigned(_ code: SecStaticCode) -> Bool {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return false }
        let flags = (dict[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        if flags & SecCodeSignatureFlags.adhoc.rawValue != 0 { return false }
        let certs = dict[kSecCodeInfoCertificates as String] as? [Any] ?? []
        return !certs.isEmpty
    }

    static func satisfies(_ bundle: URL, _ requirement: SecRequirement) -> Bool {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &staticCode) == errSecSuccess, let staticCode else { return false }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        return SecStaticCodeCheckValidity(staticCode, flags, requirement) == errSecSuccess
    }

    // MARK: - Installing

    /// Why the app at `target` cannot replace itself, or nil if it can.
    /// Checked before anything is downloaded, so the user is never left
    /// with a quit app and no update.
    public static func installProblem(target: URL) -> String? {
        let path = target.path
        guard target.pathExtension == "app" else {
            return "Updates can only be installed into Clacktile.app (this copy is running as a bare binary)."
        }
        if path.contains("/AppTranslocation/") {
            return "macOS is running Clacktile from a temporary, read-only location. Move Clacktile.app to your Applications folder, open it from there, then update."
        }
        if path.hasPrefix("/Volumes/") {
            var fs = statfs()
            if statfs(path, &fs) == 0, fs.f_flags & UInt32(MNT_RDONLY) != 0 {
                return "Clacktile is running from a disk image. Copy it to your Applications folder first."
            }
        }
        let parent = target.deletingLastPathComponent().path
        let fm = FileManager.default
        guard fm.isWritableFile(atPath: parent), fm.isWritableFile(atPath: path) else {
            return "Clacktile can’t replace itself in \((parent as NSString).abbreviatingWithTildeInPath) (no write permission). Move Clacktile.app to ~/Applications, or download the update manually."
        }
        return nil
    }

    /// Copies the staged bundle beside `target` and writes the helper. Any
    /// failure here (disk full, permissions) is reported while the app is
    /// still running.
    public static func prepareInstall(_ staged: StagedUpdate, target: URL, cacheDirectory: URL) throws -> InstallPlan {
        if let problem = installProblem(target: target) { throw UpdateError.notInstallable(problem) }
        let fm = FileManager.default
        let dir = target.deletingLastPathComponent()
        let base = target.deletingPathExtension().lastPathComponent
        let besideNew = dir.appendingPathComponent(".\(base)-update-\(staged.build).app", isDirectory: true)
        let backup = dir.appendingPathComponent(".\(base)-old-\(staged.build).app", isDirectory: true)
        try? fm.removeItem(at: besideNew)
        // ditto keeps symlinks, xattrs and the signature intact.
        let copy = run("/usr/bin/ditto", [staged.bundleURL.path, besideNew.path])
        guard copy.status == 0 else {
            try? fm.removeItem(at: besideNew)
            throw UpdateError.installFailed("couldn’t copy the new version next to the old one (\(copy.output))")
        }
        let script = staged.workDirectory.appendingPathComponent("install-update.sh")
        do {
            try helperScript.write(to: script, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        } catch {
            try? fm.removeItem(at: besideNew)
            throw UpdateError.installFailed("couldn’t write the install helper (\(error.localizedDescription))")
        }
        return InstallPlan(target: target, staged: besideNew, backup: backup, script: script,
                           cleanup: staged.workDirectory,
                           log: cacheDirectory.appendingPathComponent(logFileName))
    }

    /// Spawns the helper in its own session (so it survives our exit) with
    /// every path passed as a positional parameter. `relauncher` is
    /// /usr/bin/open in the app; the self-test passes a stand-in.
    @discardableResult
    public static func launchHelper(_ plan: InstallPlan, waitingFor pid: pid_t,
                                    relauncher: String = "/usr/bin/open") throws -> pid_t {
        let argv = ["/bin/sh", plan.script.path, String(pid), plan.target.path, plan.staged.path,
                    plan.backup.path, plan.cleanup.path, relauncher, plan.log.path]
        var attr = posix_spawnattr_t(bitPattern: 0)
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // New session: no controlling terminal and not in our process group,
        // so nothing that happens to us on quit reaches the helper. Close
        // every inherited descriptor except the three set up below.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var actions = posix_spawn_file_actions_t(bitPattern: 0)
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for fd: Int32 in [0, 1, 2] {
            posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", fd == 0 ? O_RDONLY : O_WRONLY, 0)
        }
        var cArgs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
        defer { for p in cArgs { free(p) } }
        let env: [UnsafeMutablePointer<CChar>?] = [strdup("PATH=/usr/bin:/bin:/usr/sbin:/sbin"), nil]
        defer { for p in env { free(p) } }
        var child: pid_t = 0
        let rc = posix_spawn(&child, "/bin/sh", &actions, &attr, &cArgs, env)
        guard rc == 0 else { throw UpdateError.installFailed("couldn’t start the install helper (\(String(cString: strerror(rc))))") }
        return child
    }

    /// The helper. A constant: nothing is ever interpolated into it.
    public static let helperScript = #"""
    #!/bin/sh
    # Clacktile update helper (written by the app, run once, then deleted).
    # $1 pid to wait for     $2 installed bundle   $3 new bundle (same folder)
    # $4 backup path         $5 folder to delete   $6 relaunch command
    # $7 log file
    pid=$1 target=$2 staged=$3 backup=$4 cleanup=$5 relaunch=$6 log=$7
    exec >>"$log" 2>&1 </dev/null
    trap '' HUP INT
    echo "--- $(/bin/date '+%Y-%m-%d %H:%M:%S') update: waiting for pid $pid"
    n=0
    while /bin/kill -0 "$pid" 2>/dev/null; do
        n=$((n + 1))
        if [ "$n" -ge 600 ]; then
            echo "gave up: pid $pid still running after 60 s"
            /bin/rm -rf "$staged"
            exit 1
        fi
        /bin/sleep 0.1
    done
    /bin/rm -rf "$backup"
    if ! /bin/mv "$target" "$backup"; then
        echo "failed: could not move the old version aside"
        /bin/rm -rf "$staged"
        "$relaunch" "$target"
        exit 1
    fi
    if ! /bin/mv "$staged" "$target"; then
        echo "failed: could not move the new version in; restoring the old one"
        /bin/mv "$backup" "$target"
        "$relaunch" "$target"
        exit 1
    fi
    /usr/bin/xattr -dr com.apple.quarantine "$target" 2>/dev/null
    "$relaunch" "$target"
    /bin/rm -rf "$backup" "$cleanup"
    echo "installed $target"
    exit 0
    """#

    // MARK: - Process helper

    /// Runs a tool to completion; output is stdout+stderr, trimmed and
    /// shortened (it only ever ends up in an error message).
    static func run(_ tool: String, _ args: [String]) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        do {
            try p.run()
        } catch {
            return (-1, error.localizedDescription)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(decoding: data.prefix(2000), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        return (p.terminationStatus, text)
    }
}

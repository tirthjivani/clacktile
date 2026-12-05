// User sound packs: discovery and loading.
//
// Packs live in ~/Library/Application Support/Clacktile/Packs/<folder>/ and
// come in two formats (see docs/SOUND_PACKS.md):
//  * Clacktile native: audio files named by slot (down-space.wav, up-1.wav, ...)
//    plus an optional pack.json.
//  * Mechvibes: a config.json in the Mechvibes V1/V2 format (MechvibesPack.swift).
//
// scan() is cheap (directory listing + small JSON reads) and safe to call on
// the main thread. load() decodes audio and must run on a background queue.

import Foundation

public struct PackInfo: Sendable, Identifiable, Equatable {
    public enum Format: Sendable { case clacktile, mechvibes }
    public let id: String      // "pack:<folder name>"
    public let name: String
    public let url: URL        // the pack folder (the folder holding the pack's files)
    public let format: Format

    public init(id: String, name: String, url: URL, format: Format) {
        self.id = id
        self.name = name
        self.url = url
        self.format = format
    }
}

public enum PackError: Error, LocalizedError {
    case packMissing(String)
    case invalidJSON(file: String, detail: String)
    case invalidConfig(String)
    case unsupportedVersion(String)
    case missingFile(String)
    case needsFFmpeg(String)
    case decodeFailed(String, String)
    case conversionFailed(String, String)
    case noStandardSound(String)
    case noUsableSounds(String)
    case tooLarge(limitMB: Int)
    case invalidSampleRate(Double)

    public var errorDescription: String? {
        switch self {
        case .packMissing(let path):
            return "The sound pack folder \(path) no longer exists."
        case .invalidJSON(let file, let detail):
            return "\(file) is not valid JSON: \(detail)"
        case .invalidConfig(let detail):
            return "The pack's config.json is not a usable Mechvibes config: \(detail)"
        case .unsupportedVersion(let version):
            return "This pack uses Mechvibes config version \(version), which Clacktile does not understand yet."
        case .missingFile(let name):
            return "The sound file \"\(name)\" is missing from the pack folder."
        case .needsFFmpeg(let name):
            return "\"\(name)\" is Ogg/Opus audio, which macOS cannot decode on this system. "
                + "Install ffmpeg (brew install ffmpeg) and select the pack again, "
                + "or convert the pack's audio to WAV or FLAC."
        case .decodeFailed(let name, let detail):
            return "Could not decode \"\(name)\": \(detail)"
        case .conversionFailed(let name, let detail):
            return "ffmpeg could not convert \"\(name)\": \(detail)"
        case .noStandardSound(let pack):
            return "\"\(pack)\" has no sound for ordinary keys. Add at least one file named like "
                + "down.wav, down-1.wav or down-standard.wav."
        case .noUsableSounds(let pack):
            return "\"\(pack)\" does not contain any audible key sounds."
        case .tooLarge(let limit):
            return "This pack is too large: its decoded audio exceeds \(limit) MB. "
                + "Trim the recordings (key sounds rarely need more than a second each)."
        case .invalidSampleRate(let rate):
            return "Cannot load sounds at an output sample rate of \(rate) Hz."
        }
    }
}

public enum PackLibrary {
    /// ~/Library/Application Support/Clacktile/Packs, created on access.
    public static var directory: URL {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let dir = base.appendingPathComponent("Clacktile", isDirectory: true)
            .appendingPathComponent("Packs", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Every pack folder, sorted by name. Unreadable folders and folders that
    /// are neither format are skipped.
    public static func scan() -> [PackInfo] {
        scan(in: directory)
    }

    /// Same as `scan()` for an arbitrary root (used by tests and tools).
    public static func scan(in root: URL) -> [PackInfo] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]) else { return [] }

        var packs: [PackInfo] = []
        for entry in entries {
            guard isDirectory(entry) else { continue }
            let folderName = entry.lastPathComponent
            guard let (url, format) = detect(entry) else { continue }
            let name = displayName(url: url, format: format) ?? folderName
            packs.append(PackInfo(id: "pack:" + folderName, name: name, url: url, format: format))
        }
        packs.sort {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        return packs
    }

    /// Removes leftover `.tmp-*` files (older than two conversion timeouts)
    /// and `.wav` conversions unused for 30 days from `directory`. Returns how
    /// many files were removed. The loader runs the same sweep after every
    /// conversion, so the app never needs to call this.
    @discardableResult
    public static func pruneConversionCache(in directory: URL, now: Date = Date()) -> Int {
        FFmpeg.pruneCache(in: directory, keeping: [], samePathPrefix: nil, now: now)
    }

    /// Decodes a pack into a SoundSet at `sampleRate`. Background queue only.
    public static func load(_ pack: PackInfo, sampleRate: Double) throws -> SoundSet {
        guard sampleRate.isFinite, sampleRate >= 8_000, sampleRate <= 768_000 else {
            throw PackError.invalidSampleRate(sampleRate)
        }
        guard isDirectory(pack.url) else {
            throw PackError.packMissing((pack.url.path as NSString).abbreviatingWithTildeInPath)
        }
        switch pack.format {
        case .mechvibes:
            return try MechvibesPack.load(folder: pack.url, id: pack.id, name: pack.name, sampleRate: sampleRate)
        case .clacktile:
            return try ClacktileNativePack.load(folder: pack.url, id: pack.id, name: pack.name, sampleRate: sampleRate)
        }
    }

    // MARK: Detection

    /// Format of a folder. Also looks one level down when the folder holds a
    /// single subfolder that is a pack: unzipping "Pack.zip" often yields
    /// Pack/Pack/config.json, and users should not have to fix that by hand.
    static func detect(_ folder: URL) -> (URL, PackInfo.Format)? {
        if let format = directFormat(folder) { return (folder, format) }
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        else { return nil }
        let subfolders = children.filter { isDirectory($0) && $0.lastPathComponent != "__MACOSX" }
        let hasOwnAudio = children.contains { AudioDecode.audioExtensions.contains($0.pathExtension.lowercased()) }
        guard subfolders.count == 1, !hasOwnAudio, let format = directFormat(subfolders[0]) else { return nil }
        return (subfolders[0], format)
    }

    private static func directFormat(_ folder: URL) -> PackInfo.Format? {
        let fm = FileManager.default
        if fm.fileExists(atPath: folder.appendingPathComponent(MechvibesPack.configFileName).path) {
            return .mechvibes
        }
        guard let files = try? fm.contentsOfDirectory(atPath: folder.path) else { return nil }
        for file in files where ClacktileNativePack.slot(forFileName: file) != nil {
            return .clacktile
        }
        return nil
    }

    private static func displayName(url: URL, format: PackInfo.Format) -> String? {
        let file = format == .mechvibes ? MechvibesPack.configFileName : ClacktileNativePack.manifestFileName
        // A broken config still lists the pack (under its folder name) so the
        // user gets a clear error when selecting it instead of a silent omission.
        guard let object = try? PackJSON.readObject(url.appendingPathComponent(file)),
              let name = object["name"] as? String else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }
}

// MARK: - JSON

enum PackJSON {
    /// Parses a JSON object file. JSON5 leniency (comments, trailing commas)
    /// is enabled because community packs are hand-edited.
    static func readObject(_ url: URL) throws -> [String: Any] {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw PackError.missingFile(url.lastPathComponent)
        }
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data, options: [.json5Allowed])
        } catch {
            let ns = error as NSError
            let detail = (ns.userInfo[NSDebugDescriptionErrorKey] as? String) ?? ns.localizedDescription
            throw PackError.invalidJSON(file: url.lastPathComponent, detail: detail)
        }
        guard let object = parsed as? [String: Any] else {
            throw PackError.invalidJSON(file: url.lastPathComponent, detail: "the top level must be an object { … }")
        }
        return object
    }

    /// Number from a JSON value (NSNumber or numeric string), else nil.
    static func double(_ value: Any?) -> Double? {
        if let n = value as? NSNumber {
            // JSON true/false also arrive as NSNumber; they are not numbers here.
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        if let s = value as? String, let d = Double(s.trimmingCharacters(in: .whitespaces)), d.isFinite {
            return d
        }
        return nil
    }
}

// MARK: - Clacktile native format

enum ClacktileNativePack {
    static let manifestFileName = "pack.json"

    /// Words accepted after the down/up prefix, per key class.
    static let classWords: [(word: String, keyClass: KeyClass)] = [
        ("standard", .standard), ("std", .standard), ("normal", .standard),
        ("regular", .standard), ("alpha", .standard), ("key", .standard),
        ("modifier", .modifier), ("modifiers", .modifier), ("mod", .modifier),
        ("shift", .modifier), ("control", .modifier), ("ctrl", .modifier),
        ("option", .modifier), ("alt", .modifier), ("command", .modifier), ("cmd", .modifier),
        ("backspace", .backspace), ("delete", .backspace), ("del", .backspace), ("bksp", .backspace),
        ("enter", .enter), ("return", .enter),
        ("space", .space), ("spacebar", .space),
    ]
    static let directionPrefixes: [(prefix: String, direction: KeyDirection)] = [
        ("release", .up), ("press", .down), ("down", .down), ("up", .up),
    ]

    /// Slot for a file name, or nil if it is not a native-format audio file.
    ///
    /// `<down|press|up|release>` then either nothing, a digit, or a separator
    /// (`-`, `_`, space, `.`) followed by an optional class word. Unknown or
    /// missing class words mean `.standard` (`down1.wav`, `press-a.wav`).
    /// The boundary rule keeps "download.wav" or "update.mp3" out.
    static func slot(forFileName fileName: String) -> (KeyClass, KeyDirection)? {
        let url = URL(fileURLWithPath: fileName)
        guard AudioDecode.audioExtensions.contains(url.pathExtension.lowercased()) else { return nil }
        let base = url.deletingPathExtension().lastPathComponent.lowercased()
        guard !base.hasPrefix(".") else { return nil }
        for (prefix, direction) in directionPrefixes where base.hasPrefix(prefix) {
            let rest = base.dropFirst(prefix.count)
            guard let first = rest.first else { return (.standard, direction) }
            if first.isNumber { return (.standard, direction) }
            guard "-_ .".contains(first) else { return nil }
            let word = rest.drop(while: { "-_ .".contains($0) }).prefix(while: { $0.isLetter })
            if let match = classWords.first(where: { $0.word == word }) {
                return (match.keyClass, direction)
            }
            return (.standard, direction)
        }
        return nil
    }

    static func load(folder: URL, id: String, name: String, sampleRate: Double) throws -> SoundSet {
        let fm = FileManager.default
        var gain: Float = 1
        let manifest = folder.appendingPathComponent(manifestFileName)
        if fm.fileExists(atPath: manifest.path) {
            let object = try PackJSON.readObject(manifest)
            if let g = PackJSON.double(object["gain"]) { gain = Float(min(max(g, 0), 4)) }
        }

        let files: [String]
        do {
            files = try fm.contentsOfDirectory(atPath: folder.path)
        } catch {
            throw PackError.packMissing((folder.path as NSString).abbreviatingWithTildeInPath)
        }
        // Sorted so variant order (and therefore the SoundSet) is deterministic.
        let audio = files.compactMap { file -> (String, KeyClass, KeyDirection)? in
            guard let (cls, dir) = slot(forFileName: file) else { return nil }
            return (file, cls, dir)
        }.sorted { $0.0.localizedStandardCompare($1.0) == .orderedAscending }

        var builder = SoundSetBuilder(sampleRate: sampleRate)
        var classSlots = [[Int]](repeating: [], count: KeyClass.count * KeyDirection.count)
        for (file, cls, dir) in audio {
            // Same containment rule as Mechvibes packs: a symlink leading out
            // of the folder, or a non-regular file, is skipped.
            guard let url = MechvibesPack.resolve(file, in: folder) else { continue }
            let reader = try AudioDecode.Reader(url: url)
            guard let clip = try AudioDecode.clip(from: reader, startMs: nil, durationMs: nil,
                                                  targetRate: sampleRate) else { continue } // silent file
            let index = try builder.append(clip, key: file)
            classSlots[slotIndex(cls, dir)].append(index)
        }
        guard !builder.samples.isEmpty else { throw PackError.noUsableSounds(name) }
        guard !classSlots[slotIndex(.standard, .down)].isEmpty else {
            throw PackError.noStandardSound(name)
        }
        return builder.finish(id: id, name: name, classSlots: classSlots, keyOverrides: [:], gain: gain)
    }
}

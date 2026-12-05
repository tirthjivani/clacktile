// Importer for Mechvibes sound packs, the largest library of community
// keyboard recordings.
//
// Formats handled (checked against the Mechvibes and Mechvibes++ sources,
// December 2026):
//
// V1 (Mechvibes 2.x, the format of nearly every pack online):
//   { "name": "...", "key_define_type": "single" | "multi",
//     "sound": "sound.ogg", "includes_numpad": false,
//     "defines": { "<uiohook code>": [startMs, durationMs] | "file.wav" | null } }
//   * "single": every key is a [start, duration] slice of `sound`.
//   * "multi": every key names its own file; `sound` is unused.
//   * Keys are libuiohook codes (UIOHookKeyMap). null entries are skipped.
//   * A zero-padded code ("01", "030") is that key's *release* sound: the
//     convention Mechvibes++ mouse packs and some keyboard packs use.
//   * Mechvibes++ `"compatibility": true` packs prefix one zero for the press
//     ("030") and two for the release ("0030").
//
// V2 (current Mechvibes):
//   { "name": "...", "definition_method": "single" | "multi", "audio_file": "...",
//     "definitions" | "defs": { "KeyA": { "timing": [[startMs, endMs], ...],
//                                          "audio_file": "a.ogg" } } }
//   * Keys are W3C KeyboardEvent.code names.
//   * One timing segment = press only; two = press + release; more than two
//     plays nothing (as Mechvibes does). Note: [start, END], not duration.
//   * In "multi" packs `timing` is optional (whole file) and a key without
//     its own audio_file uses the pack's audio_file.
//
// Every defined key becomes a keyOverride; the class slots are filled from
// representative keys so keys the pack does not define still sound right.

import Foundation

enum MechvibesPack {
    static let configFileName = "config.json"

    /// One key sound to decode.
    struct Entry {
        let macKey: UInt16
        let direction: KeyDirection
        let file: String          // relative to the pack folder
        let startMs: Double?      // nil = start of file
        let durationMs: Double?   // nil = to the end of the file
        let isFallback: Bool      // Num-Lock-off numpad alias: loses to the key's own code
    }

    static func load(folder: URL, id: String, name: String, sampleRate: Double) throws -> SoundSet {
        let config = try PackJSON.readObject(folder.appendingPathComponent(configFileName))
        if let version = PackJSON.double(config["config_version"]), version > 2 {
            throw PackError.unsupportedVersion(String(format: "%g", version))
        }

        let entries: [Entry]
        let mainFile: String?
        if let defs = (config["definitions"] ?? config["defs"]) as? [String: Any] {
            (entries, mainFile) = try parseV2(config, definitions: defs)
        } else if let defines = config["defines"] as? [String: Any] {
            (entries, mainFile) = try parseV1(config, defines: defines)
        } else {
            throw PackError.invalidConfig(
                "it has neither \"defines\" (Mechvibes 1) nor \"definitions\" (Mechvibes 2).")
        }
        return try build(entries: resolvePriorities(entries), mainFile: mainFile,
                         folder: folder, id: id, name: name, sampleRate: sampleRate)
    }

    // MARK: Parsing

    static func parseV1(_ config: [String: Any], defines: [String: Any]) throws -> ([Entry], String?) {
        let method = ((config["key_define_type"] as? String) ?? "single").lowercased()
        let isMulti = method == "multi"
        let compatibility = (config["compatibility"] as? Bool) ?? false
        let sound = (config["sound"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if !isMulti && sound == nil {
            throw PackError.invalidConfig("a \"single\" pack needs a \"sound\" file name.")
        }

        // Numeric order so duplicate definitions resolve the same way every time.
        let keys = defines.keys.sorted { (Int($0) ?? .max, $0) < (Int($1) ?? .max, $1) }
        var entries: [Entry] = []
        for key in keys {
            let value = defines[key]
            if value == nil || value is NSNull { continue }
            let digits = key.trimmingCharacters(in: .whitespaces)
            guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let code = Int(digits), code > 0 else { continue }
            let zeros = digits.prefix(while: { $0 == "0" }).count
            let direction: KeyDirection = compatibility
                ? (zeros >= 2 ? .up : .down)
                : (zeros >= 1 ? .up : .down)
            guard let resolved = UIOHookKeyMap.macKeyCode(forUIOHookCode: code) else { continue }

            if isMulti {
                guard let file = value as? String, !file.isEmpty, file != "null" else { continue }
                entries.append(Entry(macKey: resolved.macKeyCode, direction: direction, file: file,
                                     startMs: nil, durationMs: nil, isFallback: resolved.isFallback))
            } else {
                guard let pair = value as? [Any], pair.count >= 2,
                      let start = PackJSON.double(pair[0]), let duration = PackJSON.double(pair[1]),
                      start >= 0, duration > 0, let sound else { continue }
                entries.append(Entry(macKey: resolved.macKeyCode, direction: direction, file: sound,
                                     startMs: start, durationMs: duration, isFallback: resolved.isFallback))
            }
        }
        return (entries, isMulti ? nil : sound)
    }

    static func parseV2(_ config: [String: Any], definitions: [String: Any]) throws -> ([Entry], String?) {
        let mainFile = (config["audio_file"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let declared = (config["definition_method"] as? String)?.lowercased()
        let isMulti = declared.map { $0 == "multi" } ?? (mainFile == nil)
        if !isMulti && mainFile == nil {
            throw PackError.invalidConfig("a \"single\" pack needs an \"audio_file\".")
        }

        var entries: [Entry] = []
        for keyName in definitions.keys.sorted() {
            guard let def = definitions[keyName] as? [String: Any],
                  let macKey = UIOHookKeyMap.macKeyCode(forW3CCode: keyName) else { continue }
            let ownFile = (def["audio_file"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            guard let file = isMulti ? (ownFile ?? mainFile) : mainFile else { continue }

            guard let timing = def["timing"] as? [Any] else {
                // Only multi packs may omit timing: the key plays its whole file.
                if isMulti {
                    entries.append(Entry(macKey: macKey, direction: .down, file: file,
                                         startMs: nil, durationMs: nil, isFallback: false))
                }
                continue
            }
            // Mechvibes plays nothing for a key with more than two segments.
            guard timing.count == 1 || timing.count == 2 else { continue }
            for (i, segment) in timing.enumerated() {
                guard let pair = segment as? [Any], pair.count == 2,
                      let start = PackJSON.double(pair[0]), let end = PackJSON.double(pair[1]),
                      start >= 0, end > start else { continue }
                entries.append(Entry(macKey: macKey, direction: i == 0 ? .down : .up, file: file,
                                     startMs: start, durationMs: end - start, isFallback: false))
            }
        }
        return (entries, isMulti ? nil : mainFile)
    }

    /// One entry per (key, direction): the first primary definition wins;
    /// a fallback alias is used only when the key has no primary one.
    static func resolvePriorities(_ entries: [Entry]) -> [Entry] {
        var chosen: [Int: Entry] = [:]
        for entry in entries {
            let slot = keyOverrideIndex(entry.macKey, entry.direction)
            if let existing = chosen[slot] {
                if existing.isFallback && !entry.isFallback { chosen[slot] = entry }
            } else {
                chosen[slot] = entry
            }
        }
        return chosen.keys.sorted().compactMap { chosen[$0] }
    }

    // MARK: Building

    static func build(entries: [Entry], mainFile: String?, folder: URL,
                      id: String, name: String, sampleRate: Double) throws -> SoundSet {
        guard !entries.isEmpty else {
            throw PackError.invalidConfig("none of its key definitions map to keys on a Mac keyboard.")
        }
        // Decode file by file so at most one file is open at a time.
        var order: [String] = []
        var byFile: [String: [Entry]] = [:]
        for entry in entries {
            if byFile[entry.file] == nil { order.append(entry.file) }
            byFile[entry.file, default: []].append(entry)
        }

        var builder = SoundSetBuilder(sampleRate: sampleRate)
        var overrides: [Int: [Int]] = [:]
        var firstSkippedError: PackError?

        for file in order {
            let reader: AudioDecode.Reader
            do {
                guard let url = resolve(file, in: folder) else { throw PackError.missingFile(file) }
                reader = try AudioDecode.Reader(url: url)
            } catch let error as PackError {
                switch error {
                case .missingFile, .decodeFailed, .conversionFailed:
                    // The single file of a "single" pack is essential; in a
                    // "multi" pack only the keys using this file go silent
                    // (as in Mechvibes), unless nothing at all decodes. A
                    // corrupt .ogg reaches here as conversionFailed when
                    // ffmpeg is installed; a broken ffmpeg fails every file,
                    // so the pack still ends with firstSkippedError below.
                    if file == mainFile { throw error }
                    if firstSkippedError == nil { firstSkippedError = error }
                    continue
                default:
                    throw error // needs ffmpeg: affects the whole pack
                }
            }
            // Start order: compressed files are decoded forward only, so this
            // makes the whole file a single decoding pass (see AudioDecode.Reader).
            let slices = (byFile[file] ?? []).sorted { ($0.startMs ?? 0) < ($1.startMs ?? 0) }
            for entry in slices {
                let key = "\(file)|\(entry.startMs ?? -1)|\(entry.durationMs ?? -1)"
                let index = try builder.sample(forKey: key) {
                    try AudioDecode.clip(from: reader, startMs: entry.startMs,
                                         durationMs: entry.durationMs, targetRate: sampleRate)
                }
                if let index {
                    overrides[keyOverrideIndex(entry.macKey, entry.direction)] = [index]
                }
            }
        }

        let classSlots = defaultClassSlots(from: overrides)
        guard !classSlots[slotIndex(.standard, .down)].isEmpty else {
            if let firstSkippedError { throw firstSkippedError }
            throw PackError.noUsableSounds(name)
        }
        return builder.finish(id: id, name: name, classSlots: classSlots, keyOverrides: overrides, gain: 1)
    }

    /// Resolves a pack-relative path, refusing anything that escapes the
    /// pack folder (absolute paths, "../", and symlinks inside the pack that
    /// point outside it, which zip/tar archives preserve) and anything that is
    /// not a regular file (a FIFO or device would block the load queue).
    /// A missing file still resolves, so it is reported as missingFile.
    static func resolve(_ relative: String, in folder: URL) -> URL? {
        // Packs authored on Windows sometimes write "sounds\\a.wav".
        let relative = relative.replacingOccurrences(of: "\\", with: "/")
        guard !relative.hasPrefix("/"), !relative.hasPrefix("~") else { return nil }
        let base = folder.standardizedFileURL.resolvingSymlinksInPath()
        // Resolve links on the joined path too, so the prefix check runs on
        // the real file location (base is resolved the same way, keeping
        // /private/tmp vs /tmp consistent).
        let url = base.appendingPathComponent(relative).standardizedFileURL.resolvingSymlinksInPath()
        let basePath = base.path.hasSuffix("/") ? base.path : base.path + "/"
        guard url.path.hasPrefix(basePath) else { return nil }
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile != false else { return nil }
        return url
    }

    // MARK: Class defaults

    /// Letters by English frequency, then digits and punctuation: the keys
    /// whose sounds best represent "an ordinary key".
    static let standardKeys: [UInt16] = [
        0x0E, 0x11, 0x00, 0x1F, 0x22, 0x2D, 0x01, 0x0F, 0x04, 0x25, 0x02, 0x08, 0x20, // E T A O I N S R H L D C U
        0x2E, 0x03, 0x23, 0x05, 0x0D, 0x10, 0x0B, 0x09, 0x28, 0x07, 0x26, 0x0C, 0x06, // M F P G W Y B V K X J Q Z
        0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1A, 0x1C, 0x19, 0x1D,                   // 1-0
        0x2B, 0x2F, 0x29, 0x27, 0x2C, 0x21, 0x1E, 0x1B, 0x18, 0x32, 0x2A,             // , . ; ' / [ ] - = ` \
    ]
    static let modifierKeys: [UInt16] = [0x38, 0x3C, 0x3B, 0x3E, 0x3A, 0x3D, 0x37, 0x36, 0x39, 0x30, 0x35]
    static let backspaceKeys: [UInt16] = [0x33, 0x75]
    static let enterKeys: [UInt16] = [0x24, 0x4C]
    static let spaceKeys: [UInt16] = [0x31]

    static let maxStandardVariants = 8
    static let maxOtherVariants = 4

    static func defaultClassSlots(from overrides: [Int: [Int]]) -> [[Int]] {
        func collect(_ keys: [UInt16], _ dir: KeyDirection, limit: Int) -> [Int] {
            var out: [Int] = []
            for key in keys {
                for index in overrides[keyOverrideIndex(key, dir)] ?? [] where !out.contains(index) {
                    out.append(index)
                    if out.count == limit { return out }
                }
            }
            return out
        }
        var slots = [[Int]](repeating: [], count: KeyClass.count * KeyDirection.count)
        for dir in KeyDirection.allCases {
            slots[slotIndex(.standard, dir)] = collect(standardKeys, dir, limit: maxStandardVariants)
            slots[slotIndex(.modifier, dir)] = collect(modifierKeys, dir, limit: maxOtherVariants)
            slots[slotIndex(.backspace, dir)] = collect(backspaceKeys, dir, limit: maxOtherVariants)
            slots[slotIndex(.enter, dir)] = collect(enterKeys, dir, limit: maxOtherVariants)
            slots[slotIndex(.space, dir)] = collect(spaceKeys, dir, limit: maxOtherVariants)
        }
        // A pack that defines no ordinary keys (e.g. only F-keys or numpad)
        // still needs a standard press sound: use whatever presses it has.
        if slots[slotIndex(.standard, .down)].isEmpty {
            let allKeys = (0..<UInt16(128)).map { $0 }
            slots[slotIndex(.standard, .down)] = collect(allKeys, .down, limit: maxStandardVariants)
        }
        return slots
    }
}

// Built-in presets made from real recordings rather than synthesis.
//
// They ship inside the app bundle (Contents/Resources/Sounds/<folder>) in the
// native pack format, are listed in the menu right after the synthesised
// presets, and are stored in settings as `builtin:<id>` like those. Loading
// goes through the same decoder as user packs, on the load queue.

import Foundation

public struct BundledSound: Sendable, Identifiable, Equatable {
    public let id: String       // stable settings id, e.g. "typewriter"
    public let name: String     // menu title
    public let blurb: String    // menu tooltip
    public let folder: String   // under Contents/Resources/Sounds/
}

public enum BundledSounds {
    /// Menu order.
    public static let all: [BundledSound] = [
        BundledSound(
            id: "typewriter",
            name: "Typewriter",
            blurb: "Real 1940 Erika 5 mechanical typewriter, with the bell and carriage return on Return.",
            folder: "typewriter"),
    ]

    public static func sound(id: String) -> BundledSound? {
        all.first { $0.id == id }
    }

    /// Where the bundled sounds live. Overridable for the bench, which runs
    /// outside an app bundle and points this at the repo's Resources/Sounds.
    nonisolated(unsafe) public static var root: URL? =
        Bundle.main.resourceURL?.appendingPathComponent("Sounds", isDirectory: true)

    /// The sound's folder, or nil when it is not present (e.g. `swift run`).
    public static func url(for sound: BundledSound) -> URL? {
        guard let dir = root?.appendingPathComponent(sound.folder, isDirectory: true) else { return nil }
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir) && isDir.boolValue ? dir : nil
    }

    /// Sounds actually available in this build.
    public static var available: [BundledSound] {
        all.filter { url(for: $0) != nil }
    }

    /// Decode on a background queue (same cost as a user pack).
    public static func load(_ sound: BundledSound, sampleRate: Double) throws -> SoundSet {
        guard let dir = url(for: sound) else { throw PackError.packMissing(sound.name) }
        let info = PackInfo(id: "builtin:" + sound.id, name: sound.name, url: dir, format: .clacktile)
        var set = try PackLibrary.load(info, sampleRate: sampleRate)
        set.id = "builtin:" + sound.id
        set.name = sound.name
        return set
    }
}

/// True when `id` names any built-in preset (synthesised or bundled).
public func isBuiltInPresetID(_ id: String) -> Bool {
    BuiltInProfiles.profile(id: id) != nil || BundledSounds.sound(id: id) != nil
}

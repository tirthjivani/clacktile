// Key-code translation for imported Mechvibes packs.
//
// Mechvibes V1 configs (and the Mechvibes++ fork) name keys by libuiohook
// "virtual codes" (VC_*), because the original app read the keyboard through
// iohook. Those are PC set-1 scancodes (with 0x0Exx / 0xE0xx for extended
// keys), *not* macOS virtual key codes (kVK_*). Mechvibes V2 configs name keys
// by W3C `KeyboardEvent.code` strings ("KeyA", "ShiftLeft", ...).
//
// Sources, checked against the real files (December 2026):
//  * VC_* values: libuiohook 1.2 `include/uiohook.h`.
//  * kVK -> VC table: libuiohook 1.2 `src/darwin/input_helper.c`,
//    `keycode_scancode_table` (first column, indexed by kVK). This is exactly
//    what iohook reported on a Mac, so it is what Mac-made packs contain.
//  * Alias codes: Mechvibes `src/utils/config_converter.rs`
//    (`create_iohook_to_web_key_mapping`, `NUMPAD_NAVIGATION_CODES`), which
//    documents the 0xE0xx codes other iohook builds report and the 0xEExx
//    "numpad with Num Lock off" codes that Mechvibes 2 packs also define.
//
// Everything here is a `let` table or a linear search over one: there is no
// lazily built dictionary that would stay resident after a pack is loaded.

import Foundation

/// libuiohook virtual key codes (subset relevant to Mac keyboards).
public enum UIOHookVC {
    public static let escape: UInt16 = 0x0001
    public static let f1: UInt16 = 0x003B, f2: UInt16 = 0x003C, f3: UInt16 = 0x003D
    public static let f4: UInt16 = 0x003E, f5: UInt16 = 0x003F, f6: UInt16 = 0x0040
    public static let f7: UInt16 = 0x0041, f8: UInt16 = 0x0042, f9: UInt16 = 0x0043
    public static let f10: UInt16 = 0x0044, f11: UInt16 = 0x0057, f12: UInt16 = 0x0058
    public static let f13: UInt16 = 0x005B, f14: UInt16 = 0x005C, f15: UInt16 = 0x005D
    public static let f16: UInt16 = 0x0063, f17: UInt16 = 0x0064, f18: UInt16 = 0x0065
    public static let f19: UInt16 = 0x0066, f20: UInt16 = 0x0067

    public static let backquote: UInt16 = 0x0029
    public static let d1: UInt16 = 0x0002, d2: UInt16 = 0x0003, d3: UInt16 = 0x0004
    public static let d4: UInt16 = 0x0005, d5: UInt16 = 0x0006, d6: UInt16 = 0x0007
    public static let d7: UInt16 = 0x0008, d8: UInt16 = 0x0009, d9: UInt16 = 0x000A
    public static let d0: UInt16 = 0x000B
    public static let minus: UInt16 = 0x000C
    public static let equals: UInt16 = 0x000D
    public static let backspace: UInt16 = 0x000E
    public static let tab: UInt16 = 0x000F
    public static let capsLock: UInt16 = 0x003A

    public static let a: UInt16 = 0x001E, b: UInt16 = 0x0030, c: UInt16 = 0x002E
    public static let d: UInt16 = 0x0020, e: UInt16 = 0x0012, f: UInt16 = 0x0021
    public static let g: UInt16 = 0x0022, h: UInt16 = 0x0023, i: UInt16 = 0x0017
    public static let j: UInt16 = 0x0024, k: UInt16 = 0x0025, l: UInt16 = 0x0026
    public static let m: UInt16 = 0x0032, n: UInt16 = 0x0031, o: UInt16 = 0x0018
    public static let p: UInt16 = 0x0019, q: UInt16 = 0x0010, r: UInt16 = 0x0013
    public static let s: UInt16 = 0x001F, t: UInt16 = 0x0014, u: UInt16 = 0x0016
    public static let v: UInt16 = 0x002F, w: UInt16 = 0x0011, x: UInt16 = 0x002D
    public static let y: UInt16 = 0x0015, z: UInt16 = 0x002C

    public static let openBracket: UInt16 = 0x001A
    public static let closeBracket: UInt16 = 0x001B
    public static let backSlash: UInt16 = 0x002B
    public static let semicolon: UInt16 = 0x0027
    public static let quote: UInt16 = 0x0028
    public static let enter: UInt16 = 0x001C
    public static let comma: UInt16 = 0x0033
    public static let period: UInt16 = 0x0034
    public static let slash: UInt16 = 0x0035
    public static let space: UInt16 = 0x0039

    public static let printScreen: UInt16 = 0x0E37
    public static let insert: UInt16 = 0x0E52
    public static let delete: UInt16 = 0x0E53
    public static let home: UInt16 = 0x0E47
    public static let end: UInt16 = 0x0E4F
    public static let pageUp: UInt16 = 0x0E49
    public static let pageDown: UInt16 = 0x0E51

    public static let up: UInt16 = 0xE048
    public static let left: UInt16 = 0xE04B
    public static let right: UInt16 = 0xE04D
    public static let down: UInt16 = 0xE050

    public static let numLock: UInt16 = 0x0045
    public static let kpDivide: UInt16 = 0x0E35
    public static let kpMultiply: UInt16 = 0x0037
    public static let kpSubtract: UInt16 = 0x004A
    public static let kpEquals: UInt16 = 0x0E0D
    public static let kpAdd: UInt16 = 0x004E
    public static let kpEnter: UInt16 = 0x0E1C
    public static let kpSeparator: UInt16 = 0x0053
    public static let kp1: UInt16 = 0x004F, kp2: UInt16 = 0x0050, kp3: UInt16 = 0x0051
    public static let kp4: UInt16 = 0x004B, kp5: UInt16 = 0x004C, kp6: UInt16 = 0x004D
    public static let kp7: UInt16 = 0x0047, kp8: UInt16 = 0x0048, kp9: UInt16 = 0x0049
    public static let kp0: UInt16 = 0x0052

    public static let shiftL: UInt16 = 0x002A
    public static let shiftR: UInt16 = 0x0036
    public static let controlL: UInt16 = 0x001D
    public static let controlR: UInt16 = 0x0E1D
    public static let altL: UInt16 = 0x0038
    public static let altR: UInt16 = 0x0E38
    public static let metaL: UInt16 = 0x0E5B
    public static let metaR: UInt16 = 0x0E5C
    public static let contextMenu: UInt16 = 0x0E5D

    public static let volumeMute: UInt16 = 0xE020
    public static let volumeUp: UInt16 = 0xE030
    public static let volumeDown: UInt16 = 0xE02E

    public static let katakana: UInt16 = 0x0070
    public static let underscore: UInt16 = 0x0073
    public static let yen: UInt16 = 0x007D
    public static let kpComma: UInt16 = 0x007E

    public static let undefined: UInt16 = 0x0000
}

public enum UIOHookKeyMap {
    private typealias V = UIOHookVC

    /// `table[kVK]` = the uiohook code iohook reported for that macOS key
    /// (0 = no code). 128 entries, ANSI layout plus ISO/JIS extras.
    ///
    /// Taken verbatim from libuiohook 1.2's darwin `keycode_scancode_table`,
    /// with one addition: kVK_ContextualMenu (0x6E) -> VC_CONTEXT_MENU, which
    /// libuiohook left undefined but Mechvibes packs define as 3677.
    public static let uiohookCodeForMacKeyCode: [UInt16] = [
        /* 0x00 A          */ V.a,
        /* 0x01 S          */ V.s,
        /* 0x02 D          */ V.d,
        /* 0x03 F          */ V.f,
        /* 0x04 H          */ V.h,
        /* 0x05 G          */ V.g,
        /* 0x06 Z          */ V.z,
        /* 0x07 X          */ V.x,
        /* 0x08 C          */ V.c,
        /* 0x09 V          */ V.v,
        /* 0x0A ISO §      */ V.undefined,
        /* 0x0B B          */ V.b,
        /* 0x0C Q          */ V.q,
        /* 0x0D W          */ V.w,
        /* 0x0E E          */ V.e,
        /* 0x0F R          */ V.r,
        /* 0x10 Y          */ V.y,
        /* 0x11 T          */ V.t,
        /* 0x12 1          */ V.d1,
        /* 0x13 2          */ V.d2,
        /* 0x14 3          */ V.d3,
        /* 0x15 4          */ V.d4,
        /* 0x16 6          */ V.d6,
        /* 0x17 5          */ V.d5,
        /* 0x18 =          */ V.equals,
        /* 0x19 9          */ V.d9,
        /* 0x1A 7          */ V.d7,
        /* 0x1B -          */ V.minus,
        /* 0x1C 8          */ V.d8,
        /* 0x1D 0          */ V.d0,
        /* 0x1E ]          */ V.closeBracket,
        /* 0x1F O          */ V.o,
        /* 0x20 U          */ V.u,
        /* 0x21 [          */ V.openBracket,
        /* 0x22 I          */ V.i,
        /* 0x23 P          */ V.p,
        /* 0x24 Return     */ V.enter,
        /* 0x25 L          */ V.l,
        /* 0x26 J          */ V.j,
        /* 0x27 '          */ V.quote,
        /* 0x28 K          */ V.k,
        /* 0x29 ;          */ V.semicolon,
        /* 0x2A \          */ V.backSlash,
        /* 0x2B ,          */ V.comma,
        /* 0x2C /          */ V.slash,
        /* 0x2D N          */ V.n,
        /* 0x2E M          */ V.m,
        /* 0x2F .          */ V.period,
        /* 0x30 Tab        */ V.tab,
        /* 0x31 Space      */ V.space,
        /* 0x32 `          */ V.backquote,
        /* 0x33 Delete     */ V.backspace,
        /* 0x34 (none)     */ V.undefined,
        /* 0x35 Escape     */ V.escape,
        /* 0x36 RightCmd   */ V.metaR,
        /* 0x37 Command    */ V.metaL,
        /* 0x38 Shift      */ V.shiftL,
        /* 0x39 CapsLock   */ V.capsLock,
        /* 0x3A Option     */ V.altL,
        /* 0x3B Control    */ V.controlL,
        /* 0x3C RightShift */ V.shiftR,
        /* 0x3D RightOpt   */ V.altR,
        /* 0x3E RightCtrl  */ V.controlR,
        /* 0x3F Fn         */ V.undefined,
        /* 0x40 F17        */ V.f17,
        /* 0x41 KP .       */ V.kpSeparator,
        /* 0x42 (none)     */ V.undefined,
        /* 0x43 KP *       */ V.kpMultiply,
        /* 0x44 (none)     */ V.undefined,
        /* 0x45 KP +       */ V.kpAdd,
        /* 0x46 (none)     */ V.undefined,
        /* 0x47 KP Clear   */ V.numLock,
        /* 0x48 VolumeUp   */ V.volumeUp,
        /* 0x49 VolumeDown */ V.volumeDown,
        /* 0x4A Mute       */ V.volumeMute,
        /* 0x4B KP /       */ V.kpDivide,
        /* 0x4C KP Enter   */ V.kpEnter,
        /* 0x4D (none)     */ V.undefined,
        /* 0x4E KP -       */ V.kpSubtract,
        /* 0x4F F18        */ V.f18,
        /* 0x50 F19        */ V.f19,
        /* 0x51 KP =       */ V.kpEquals,
        /* 0x52 KP 0       */ V.kp0,
        /* 0x53 KP 1       */ V.kp1,
        /* 0x54 KP 2       */ V.kp2,
        /* 0x55 KP 3       */ V.kp3,
        /* 0x56 KP 4       */ V.kp4,
        /* 0x57 KP 5       */ V.kp5,
        /* 0x58 KP 6       */ V.kp6,
        /* 0x59 KP 7       */ V.kp7,
        /* 0x5A F20        */ V.f20,
        /* 0x5B KP 8       */ V.kp8,
        /* 0x5C KP 9       */ V.kp9,
        /* 0x5D JIS Yen    */ V.yen,
        /* 0x5E JIS _      */ V.underscore,
        /* 0x5F JIS KP ,   */ V.kpComma,
        /* 0x60 F5         */ V.f5,
        /* 0x61 F6         */ V.f6,
        /* 0x62 F7         */ V.f7,
        /* 0x63 F3         */ V.f3,
        /* 0x64 F8         */ V.f8,
        /* 0x65 F9         */ V.f9,
        /* 0x66 JIS Eisu   */ V.undefined,
        /* 0x67 F11        */ V.f11,
        /* 0x68 JIS Kana   */ V.katakana,
        /* 0x69 F13        */ V.f13,
        /* 0x6A F16        */ V.f16,
        /* 0x6B F14        */ V.f14,
        /* 0x6C (none)     */ V.undefined,
        /* 0x6D F10        */ V.f10,
        /* 0x6E Menu       */ V.contextMenu,
        /* 0x6F F12        */ V.f12,
        /* 0x70 (none)     */ V.undefined,
        /* 0x71 F15        */ V.f15,
        /* 0x72 Help/Ins   */ V.insert,
        /* 0x73 Home       */ V.home,
        /* 0x74 PageUp     */ V.pageUp,
        /* 0x75 FwdDelete  */ V.delete,
        /* 0x76 F4         */ V.f4,
        /* 0x77 End        */ V.end,
        /* 0x78 F2         */ V.f2,
        /* 0x79 PageDown   */ V.pageDown,
        /* 0x7A F1         */ V.f1,
        /* 0x7B Left       */ V.left,
        /* 0x7C Right      */ V.right,
        /* 0x7D Down       */ V.down,
        /* 0x7E Up         */ V.up,
        /* 0x7F (none)     */ V.undefined,
    ]

    /// Codes other iohook builds (Windows/Linux recordings) report for keys
    /// that exist on a Mac, in the 0xE0xx range. Same priority as primary codes.
    static let extendedAliases: [(code: UInt16, macKey: UInt16)] = [
        (0xE047, 0x73), // Home
        (0xE049, 0x74), // Page Up
        (0xE04F, 0x77), // End
        (0xE051, 0x79), // Page Down
        (0xE052, 0x72), // Insert -> Help/Insert
        (0xE053, 0x75), // Delete -> Forward Delete
        (0xE038, 0x3D), // Right Alt -> Right Option
        (0xE05B, 0x37), // Left Meta -> Command
        (0xE05C, 0x36), // Right Meta -> Right Command
        (0xE05D, 0x6E), // Context menu
    ]

    /// Numpad-with-Num-Lock-off codes (0xEE00 | scancode). Mechvibes 2 packs
    /// define these with the sound of the navigation key each stands for; we
    /// only use them for a key the pack did not define through its own code.
    static let numpadNavigationAliases: [(code: UInt16, macKey: UInt16)] = [
        (0xEE47, 0x73), // KP Home  -> Home
        (0xEE48, 0x7E), // KP Up    -> Up
        (0xEE49, 0x74), // KP PgUp  -> Page Up
        (0xEE4B, 0x7B), // KP Left  -> Left
        (0xEE4D, 0x7C), // KP Right -> Right
        (0xEE4F, 0x77), // KP End   -> End
        (0xEE50, 0x7D), // KP Down  -> Down
        (0xEE51, 0x79), // KP PgDn  -> Page Down
        (0xEE52, 0x72), // KP Ins   -> Help/Insert
        (0xEE53, 0x75), // KP Del   -> Forward Delete
    ]

    /// The uiohook code iohook reported for a macOS key code, or nil.
    public static func uiohookCode(forMacKeyCode keyCode: UInt16) -> UInt16? {
        guard Int(keyCode) < uiohookCodeForMacKeyCode.count else { return nil }
        let code = uiohookCodeForMacKeyCode[Int(keyCode)]
        return code == UIOHookVC.undefined ? nil : code
    }

    /// Resolution of a uiohook code found in a pack.
    public struct Resolved: Equatable, Sendable {
        public let macKeyCode: UInt16
        /// True for the Num-Lock-off numpad codes: the pack's own definition
        /// of the navigation key (if any) wins over these.
        public let isFallback: Bool
    }

    /// Maps a uiohook code from a pack to the macOS key it was recorded for.
    /// Nil for codes with no Mac key (mouse buttons, PC-only keys, 0).
    public static func macKeyCode(forUIOHookCode code: Int) -> Resolved? {
        guard code > 0, code <= Int(UInt16.max) else { return nil }
        let c = UInt16(code)
        for (kVK, vc) in uiohookCodeForMacKeyCode.enumerated() where vc == c {
            return Resolved(macKeyCode: UInt16(kVK), isFallback: false)
        }
        for alias in extendedAliases where alias.code == c {
            return Resolved(macKeyCode: alias.macKey, isFallback: false)
        }
        for alias in numpadNavigationAliases where alias.code == c {
            return Resolved(macKeyCode: alias.macKey, isFallback: true)
        }
        return nil
    }

    /// W3C `KeyboardEvent.code` (Mechvibes V2 key names) -> macOS key code.
    static let w3cCodes: [(name: String, macKey: UInt16)] = [
        ("KeyA", 0x00), ("KeyS", 0x01), ("KeyD", 0x02), ("KeyF", 0x03), ("KeyH", 0x04),
        ("KeyG", 0x05), ("KeyZ", 0x06), ("KeyX", 0x07), ("KeyC", 0x08), ("KeyV", 0x09),
        ("IntlBackslash", 0x0A), ("KeyB", 0x0B), ("KeyQ", 0x0C), ("KeyW", 0x0D),
        ("KeyE", 0x0E), ("KeyR", 0x0F), ("KeyY", 0x10), ("KeyT", 0x11),
        ("Digit1", 0x12), ("Digit2", 0x13), ("Digit3", 0x14), ("Digit4", 0x15),
        ("Digit6", 0x16), ("Digit5", 0x17), ("Equal", 0x18), ("Digit9", 0x19),
        ("Digit7", 0x1A), ("Minus", 0x1B), ("Digit8", 0x1C), ("Digit0", 0x1D),
        ("BracketRight", 0x1E), ("KeyO", 0x1F), ("KeyU", 0x20), ("BracketLeft", 0x21),
        ("KeyI", 0x22), ("KeyP", 0x23), ("Enter", 0x24), ("KeyL", 0x25), ("KeyJ", 0x26),
        ("Quote", 0x27), ("KeyK", 0x28), ("Semicolon", 0x29), ("Backslash", 0x2A),
        ("Comma", 0x2B), ("Slash", 0x2C), ("KeyN", 0x2D), ("KeyM", 0x2E),
        ("Period", 0x2F), ("Tab", 0x30), ("Space", 0x31), ("Backquote", 0x32),
        ("Backspace", 0x33), ("Escape", 0x35),
        ("MetaRight", 0x36), ("OSRight", 0x36), ("MetaLeft", 0x37), ("OSLeft", 0x37),
        ("ShiftLeft", 0x38), ("CapsLock", 0x39), ("AltLeft", 0x3A), ("ControlLeft", 0x3B),
        ("ShiftRight", 0x3C), ("AltRight", 0x3D), ("ControlRight", 0x3E), ("Fn", 0x3F),
        ("F17", 0x40), ("NumpadDecimal", 0x41), ("NumpadMultiply", 0x43),
        ("NumpadAdd", 0x45), ("NumLock", 0x47), ("NumpadClear", 0x47), ("Clear", 0x47),
        ("AudioVolumeUp", 0x48), ("AudioVolumeDown", 0x49), ("AudioVolumeMute", 0x4A),
        ("NumpadDivide", 0x4B), ("NumpadEnter", 0x4C), ("NumpadSubtract", 0x4E),
        ("F18", 0x4F), ("F19", 0x50), ("NumpadEqual", 0x51),
        ("Numpad0", 0x52), ("Numpad1", 0x53), ("Numpad2", 0x54), ("Numpad3", 0x55),
        ("Numpad4", 0x56), ("Numpad5", 0x57), ("Numpad6", 0x58), ("Numpad7", 0x59),
        ("F20", 0x5A), ("Numpad8", 0x5B), ("Numpad9", 0x5C),
        ("IntlYen", 0x5D), ("IntlRo", 0x5E), ("NumpadComma", 0x5F),
        ("F5", 0x60), ("F6", 0x61), ("F7", 0x62), ("F3", 0x63), ("F8", 0x64), ("F9", 0x65),
        ("Lang2", 0x66), ("F11", 0x67), ("Lang1", 0x68), ("KanaMode", 0x68),
        ("F13", 0x69), ("F16", 0x6A), ("F14", 0x6B), ("F10", 0x6D), ("ContextMenu", 0x6E),
        ("F12", 0x6F), ("F15", 0x71), ("Help", 0x72), ("Insert", 0x72), ("Home", 0x73),
        ("PageUp", 0x74), ("Delete", 0x75), ("F4", 0x76), ("End", 0x77), ("F2", 0x78),
        ("PageDown", 0x79), ("F1", 0x7A), ("ArrowLeft", 0x7B), ("ArrowRight", 0x7C),
        ("ArrowDown", 0x7D), ("ArrowUp", 0x7E),
    ]

    /// macOS key code for a W3C `KeyboardEvent.code` name, or nil (mouse
    /// buttons and PC-only keys such as PrintScreen have no Mac key).
    public static func macKeyCode(forW3CCode name: String) -> UInt16? {
        for entry in w3cCodes where entry.name == name { return entry.macKey }
        return nil
    }
}

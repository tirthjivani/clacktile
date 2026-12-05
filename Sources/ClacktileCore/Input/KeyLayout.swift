// Physical layout of an ANSI MacBook keyboard, indexed by macOS virtual
// keycode (the Carbon `kVK_*` values, written here as literals so this file
// does not have to import Carbon).
//
// The audio engine uses two facts per key:
//   * `keyClass` - which family of samples to play (a spacebar does not sound
//     like an alpha key);
//   * `x` - where the key sits horizontally, which drives stereo panning so a
//     keystroke on the left of the board comes from the left.
//
// `info(forKeyCode:)` is on the hot path (called from the event-tap thread for
// every keystroke), so the table is a single static array built once, and a
// lookup is one bounds check plus one indexed load: no allocation, no locks,
// no hashing.

import Foundation

public struct KeyInfo: Sendable, Equatable {
    public let keyClass: KeyClass
    /// Horizontal centre of the key, 0 = left edge of the Esc/`/Tab column,
    /// 1 = right edge of the main block. Keys outside the main block (keypad,
    /// navigation, extended function keys) map above 0.85, clamped to 1.
    public let x: Float

    public init(keyClass: KeyClass, x: Float) {
        self.keyClass = keyClass
        self.x = x
    }
}

public enum KeyLayout {
    /// Number of virtual keycodes the table covers (0..<128). Codes at or above
    /// this are not produced by Apple keyboard layouts we care about.
    public static let keyCodeCount = 128

    /// Returned for unknown/unassigned codes, per the contract.
    public static let unknown = KeyInfo(keyClass: .standard, x: 0.5)

    /// Static 128-entry table (ANSI MacBook layout). Unknown codes -> (.standard, 0.5).
    ///
    /// Note: the table is a lazily-initialised Swift global, so the *first*
    /// call builds it (one allocation, guarded by `swift_once`). The
    /// `KeyboardMonitor` touches it on the main thread in `start()` so that
    /// first call never happens on the event-tap thread.
    @inline(__always)
    public static func info(forKeyCode keyCode: UInt16) -> KeyInfo {
        let index = Int(keyCode)
        guard index < keyCodeCount else { return unknown }
        return table[index]
    }

    // MARK: - Geometry

    /// Width of the MacBook main block in key units (u). Every row sums to
    /// 14.5u: e.g. the number row is 13 x 1u keys plus a 1.5u Delete, the
    /// bottom row is fn/ctrl/opt (1u each) + cmd 1.25u + space 5u + cmd 1.25u
    /// + opt 1u + the 3u arrow cluster.
    private static let blockWidth: Float = 14.5

    /// Converts a key-centre position in key units to the normalised 0...1 x.
    private static func u(_ centre: Float) -> Float {
        min(max(centre / blockWidth, 0), 1)
    }

    /// Built exactly once. Entries not assigned below keep `unknown`.
    private static let table: [KeyInfo] = {
        var t = [KeyInfo](repeating: unknown, count: keyCodeCount)

        func std(_ code: Int, _ x: Float) { t[code] = KeyInfo(keyClass: .standard, x: x) }
        func mod(_ code: Int, _ x: Float) { t[code] = KeyInfo(keyClass: .modifier, x: x) }

        // --- Function row (MacBook: Esc 1.5u, F1-F12 1u each, Touch ID 1u).
        mod(53, u(0.75))        // kVK_Escape
        std(122, u(2.0))        // kVK_F1
        std(120, u(3.0))        // kVK_F2
        std(99, u(4.0))         // kVK_F3
        std(118, u(5.0))        // kVK_F4
        std(96, u(6.0))         // kVK_F5
        std(97, u(7.0))         // kVK_F6
        std(98, u(8.0))         // kVK_F7
        std(100, u(9.0))        // kVK_F8
        std(101, u(10.0))       // kVK_F9
        std(109, u(11.0))       // kVK_F10
        std(103, u(12.0))       // kVK_F11
        std(111, u(13.0))       // kVK_F12
        // Media keys on external Apple keyboards sit over F10-F12.
        std(74, u(11.0))        // kVK_Mute
        std(73, u(12.0))        // kVK_VolumeDown
        std(72, u(13.0))        // kVK_VolumeUp

        // --- Number row: ` 1 2 3 4 5 6 7 8 9 0 - = (1u each), Delete 1.5u.
        std(50, u(0.5))         // kVK_ANSI_Grave
        std(10, u(0.5))         // kVK_ISO_Section (ISO boards put it where ` is)
        std(18, u(1.5))         // kVK_ANSI_1
        std(19, u(2.5))         // kVK_ANSI_2
        std(20, u(3.5))         // kVK_ANSI_3
        std(21, u(4.5))         // kVK_ANSI_4
        std(23, u(5.5))         // kVK_ANSI_5
        std(22, u(6.5))         // kVK_ANSI_6
        std(26, u(7.5))         // kVK_ANSI_7
        std(28, u(8.5))         // kVK_ANSI_8
        std(25, u(9.5))         // kVK_ANSI_9
        std(29, u(10.5))        // kVK_ANSI_0
        std(27, u(11.5))        // kVK_ANSI_Minus
        std(24, u(12.5))        // kVK_ANSI_Equal
        std(93, u(13.25))       // kVK_JIS_Yen (JIS: between = and Delete)
        t[51] = KeyInfo(keyClass: .backspace, x: u(13.75))  // kVK_Delete

        // --- Top letter row: Tab 1.5u, Q..P, [ ] \ (1u each).
        mod(48, u(0.75))        // kVK_Tab
        std(12, u(2.0))         // kVK_ANSI_Q
        std(13, u(3.0))         // kVK_ANSI_W
        std(14, u(4.0))         // kVK_ANSI_E
        std(15, u(5.0))         // kVK_ANSI_R
        std(17, u(6.0))         // kVK_ANSI_T
        std(16, u(7.0))         // kVK_ANSI_Y
        std(32, u(8.0))         // kVK_ANSI_U
        std(34, u(9.0))         // kVK_ANSI_I
        std(31, u(10.0))        // kVK_ANSI_O
        std(35, u(11.0))        // kVK_ANSI_P
        std(33, u(12.0))        // kVK_ANSI_LeftBracket
        std(30, u(13.0))        // kVK_ANSI_RightBracket
        std(42, u(14.0))        // kVK_ANSI_Backslash

        // --- Home row: Caps 1.75u, A..L, ; ' (1u each), Return 1.75u.
        mod(57, u(0.875))       // kVK_CapsLock
        std(0, u(2.25))         // kVK_ANSI_A
        std(1, u(3.25))         // kVK_ANSI_S
        std(2, u(4.25))         // kVK_ANSI_D
        std(3, u(5.25))         // kVK_ANSI_F
        std(5, u(6.25))         // kVK_ANSI_G
        std(4, u(7.25))         // kVK_ANSI_H
        std(38, u(8.25))        // kVK_ANSI_J
        std(40, u(9.25))        // kVK_ANSI_K
        std(37, u(10.25))       // kVK_ANSI_L
        std(41, u(11.25))       // kVK_ANSI_Semicolon
        std(39, u(12.25))       // kVK_ANSI_Quote
        t[36] = KeyInfo(keyClass: .enter, x: u(13.625))     // kVK_Return

        // --- Bottom letter row: Shift 2.25u, Z../ (1u each), Shift 2.25u.
        mod(56, u(1.125))       // kVK_Shift
        std(6, u(2.75))         // kVK_ANSI_Z
        std(7, u(3.75))         // kVK_ANSI_X
        std(8, u(4.75))         // kVK_ANSI_C
        std(9, u(5.75))         // kVK_ANSI_V
        std(11, u(6.75))        // kVK_ANSI_B
        std(45, u(7.75))        // kVK_ANSI_N
        std(46, u(8.75))        // kVK_ANSI_M
        std(43, u(9.75))        // kVK_ANSI_Comma
        std(47, u(10.75))       // kVK_ANSI_Period
        std(44, u(11.75))       // kVK_ANSI_Slash
        std(94, u(12.5))        // kVK_JIS_Underscore (JIS: left of right shift)
        mod(60, u(13.375))      // kVK_RightShift

        // --- Space row: fn ctrl opt (1u), cmd 1.25u, space 5u, cmd 1.25u, opt 1u.
        mod(63, u(0.5))         // kVK_Function
        mod(59, u(1.5))         // kVK_Control
        mod(58, u(2.5))         // kVK_Option
        mod(55, u(3.625))       // kVK_Command
        std(102, u(4.0))        // kVK_JIS_Eisu (JIS: left of space)
        t[49] = KeyInfo(keyClass: .space, x: u(6.75))       // kVK_Space
        std(104, u(9.5))        // kVK_JIS_Kana (JIS: right of space)
        mod(54, u(9.875))       // kVK_RightCommand
        mod(61, u(11.0))        // kVK_RightOption
        // No right control on a MacBook; on external boards it is right of
        // right option.
        mod(62, u(11.75))       // kVK_RightControl

        // --- Arrows. Physically they are the last 3u of the space row, but the
        // contract puts them (with every other off-block key) above 0.85 so
        // they read clearly as "right side".
        std(123, 0.88)          // kVK_LeftArrow
        std(125, 0.93)          // kVK_DownArrow
        std(126, 0.93)          // kVK_UpArrow
        std(124, 0.98)          // kVK_RightArrow

        // --- Navigation cluster (external keyboards): Help/Insert, Home,
        // PageUp over Forward Delete, End, PageDown.
        std(114, 0.88)          // kVK_Help
        std(115, 0.93)          // kVK_Home
        std(116, 0.98)          // kVK_PageUp
        t[117] = KeyInfo(keyClass: .backspace, x: 0.88)     // kVK_ForwardDelete
        std(119, 0.93)          // kVK_End
        std(121, 0.98)          // kVK_PageDown

        // --- Extended function keys F13-F20 (above the nav cluster / keypad).
        std(105, 0.88)          // kVK_F13
        std(107, 0.93)          // kVK_F14
        std(113, 0.98)          // kVK_F15
        std(106, 0.90)          // kVK_F16
        std(64, 0.93)           // kVK_F17
        std(79, 0.96)           // kVK_F18
        std(80, 0.99)           // kVK_F19
        std(90, 1.0)            // kVK_F20

        // --- Keypad, four columns at 0.91 / 0.94 / 0.97 / 1.0.
        std(71, 0.91)           // kVK_ANSI_KeypadClear
        std(81, 0.94)           // kVK_ANSI_KeypadEquals
        std(75, 0.97)           // kVK_ANSI_KeypadDivide
        std(67, 1.0)            // kVK_ANSI_KeypadMultiply
        std(89, 0.91)           // kVK_ANSI_Keypad7
        std(91, 0.94)           // kVK_ANSI_Keypad8
        std(92, 0.97)           // kVK_ANSI_Keypad9
        std(78, 1.0)            // kVK_ANSI_KeypadMinus
        std(86, 0.91)           // kVK_ANSI_Keypad4
        std(87, 0.94)           // kVK_ANSI_Keypad5
        std(88, 0.97)           // kVK_ANSI_Keypad6
        std(69, 1.0)            // kVK_ANSI_KeypadPlus
        std(83, 0.91)           // kVK_ANSI_Keypad1
        std(84, 0.94)           // kVK_ANSI_Keypad2
        std(85, 0.97)           // kVK_ANSI_Keypad3
        std(82, 0.925)          // kVK_ANSI_Keypad0 (2u wide: spans cols 1-2)
        std(65, 0.97)           // kVK_ANSI_KeypadDecimal
        std(95, 0.97)           // kVK_JIS_KeypadComma
        t[76] = KeyInfo(keyClass: .enter, x: 1.0)           // kVK_ANSI_KeypadEnter

        return t
    }()
}

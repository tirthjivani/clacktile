// The keyboard both the drawing and the sound engine use: an ANSI MacBook
// layout, 14.5u wide, as Sources/ClacktileCore/Input/KeyLayout.swift. Each
// key's sound class and stereo position come from here, so a key sounds from
// where it is drawn.

export const WIDTH = 14.5;
export const S = "standard", M = "modifier", B = "backspace", E = "enter", SP = "space";

// [code, legend, width(u), class, legend style]
//   legend style: "c" centred (letters), "w" a word in the corner (modifiers),
//   "s" two stacked glyphs (number row), "f" function row.
const ROWS = [
  { d: 0.62, keys: [["Escape", "esc", 1.5, M, "f"], ["F1", "F1", 1, S, "f"], ["F2", "F2", 1, S, "f"], ["F3", "F3", 1, S, "f"], ["F4", "F4", 1, S, "f"], ["F5", "F5", 1, S, "f"], ["F6", "F6", 1, S, "f"], ["F7", "F7", 1, S, "f"], ["F8", "F8", 1, S, "f"], ["F9", "F9", 1, S, "f"], ["F10", "F10", 1, S, "f"], ["F11", "F11", 1, S, "f"], ["F12", "F12", 1, S, "f"], ["Power", "", 1, M, "f"]] },
  { d: 1, keys: [["Backquote", "~\n`", 1, S, "s"], ["Digit1", "!\n1", 1, S, "s"], ["Digit2", "@\n2", 1, S, "s"], ["Digit3", "#\n3", 1, S, "s"], ["Digit4", "$\n4", 1, S, "s"], ["Digit5", "%\n5", 1, S, "s"], ["Digit6", "^\n6", 1, S, "s"], ["Digit7", "&\n7", 1, S, "s"], ["Digit8", "*\n8", 1, S, "s"], ["Digit9", "(\n9", 1, S, "s"], ["Digit0", ")\n0", 1, S, "s"], ["Minus", "_\n-", 1, S, "s"], ["Equal", "+\n=", 1, S, "s"], ["Backspace", "delete", 1.5, B, "w"]] },
  { d: 1, keys: [["Tab", "tab", 1.5, M, "w"], ["KeyQ", "Q"], ["KeyW", "W"], ["KeyE", "E"], ["KeyR", "R"], ["KeyT", "T"], ["KeyY", "Y"], ["KeyU", "U"], ["KeyI", "I"], ["KeyO", "O"], ["KeyP", "P"], ["BracketLeft", "{\n[", 1, S, "s"], ["BracketRight", "}\n]", 1, S, "s"], ["Backslash", "|\n\\", 1, S, "s"]] },
  { d: 1, keys: [["CapsLock", "caps lock", 1.75, M, "w"], ["KeyA", "A"], ["KeyS", "S"], ["KeyD", "D"], ["KeyF", "F"], ["KeyG", "G"], ["KeyH", "H"], ["KeyJ", "J"], ["KeyK", "K"], ["KeyL", "L"], ["Semicolon", ":\n;", 1, S, "s"], ["Quote", "\"\n'", 1, S, "s"], ["Enter", "return", 1.75, E, "w"]] },
  { d: 1, keys: [["ShiftLeft", "shift", 2.25, M, "w"], ["KeyZ", "Z"], ["KeyX", "X"], ["KeyC", "C"], ["KeyV", "V"], ["KeyB", "B"], ["KeyN", "N"], ["KeyM", "M"], ["Comma", "<\n,", 1, S, "s"], ["Period", ">\n.", 1, S, "s"], ["Slash", "?\n/", 1, S, "s"], ["ShiftRight", "shift", 2.25, M, "w"]] },
  { d: 1, keys: [["Fn", "fn", 1, M, "w"], ["ControlLeft", "control", 1, M, "w"], ["AltLeft", "option", 1, M, "w"], ["MetaLeft", "command", 1.25, M, "w"], ["Space", "", 5, SP, "c"], ["MetaRight", "command", 1.25, M, "w"], ["AltRight", "option", 1, M, "w"], ["ArrowLeft", "◀", 1, S, "c"], ["@arrows"], ["ArrowRight", "▶", 1, S, "c"]] },
];

/** Every drawn key: {code, legend, style, cls, x, y, w, d, row}. */
export const KEYS = [];
export const DEPTH = ROWS.reduce((a, r) => a + r.d, 0);

{
  let y = 0;
  ROWS.forEach((row, ri) => {
    let x = 0;
    for (const [code, legend, w = 1, cls = S, style = "c"] of row.keys) {
      if (code === "@arrows") {
        KEYS.push({ code: "ArrowUp", legend: "▲", style: "c", cls: S, x, y, w: 1, d: row.d / 2, row: ri });
        KEYS.push({ code: "ArrowDown", legend: "▼", style: "c", cls: S, x, y: y + row.d / 2, w: 1, d: row.d / 2, row: ri });
        x += 1;
        continue;
      }
      KEYS.push({ code, legend, style, cls, x, y, w, d: row.d, row: ri });
      x += w;
    }
    y += row.d;
  });
}

const BY_CODE = new Map(KEYS.map((k) => [k.code, k]));

/** Sound class and stereo position (0 left .. 1 right) for a KeyboardEvent.code. */
export function keyInfo(code) {
  const k = BY_CODE.get(code);
  if (k) return { cls: k.cls, x: Math.min(1, (k.x + k.w / 2) / WIDTH) };
  // Keys not drawn: navigation block and keypad sit to the right.
  if (code === "Delete" || code === "NumpadEnter") return { cls: code === "Delete" ? B : E, x: 1 };
  if (code === "IntlBackslash") return { cls: S, x: 0.5 / WIDTH };
  if (code === "ContextMenu") return { cls: M, x: 0.9 };
  if (code.startsWith("Numpad") || /^(Home|End|PageUp|PageDown|Insert)$/.test(code)) return { cls: S, x: 1 };
  if (/^F1[3-9]$/.test(code)) return { cls: S, x: 1 };
  return null;
}

export const keyByCode = (code) => BY_CODE.get(code) || null;

/** The drawn key a code lights up (right-hand twins fall back to the left one). */
export function drawnCode(code) {
  if (BY_CODE.has(code)) return code;
  if (code === "ControlRight") return "ControlLeft";
  if (code === "Delete") return "Backspace";
  if (code === "NumpadEnter") return "Enter";
  return null;
}

// Soft keyboards (iOS/Android) often give an empty `code`: derive it from the character.
export function codeFromKey(key) {
  if (!key) return "";
  if (key.length === 1) {
    const c = key.toLowerCase();
    if (c >= "a" && c <= "z") return "Key" + c.toUpperCase();
    if (c >= "0" && c <= "9") return "Digit" + c;
    if (c === " ") return "Space";
    const punct = { "`": "Backquote", "~": "Backquote", "-": "Minus", "_": "Minus", "=": "Equal", "+": "Equal", "[": "BracketLeft", "{": "BracketLeft", "]": "BracketRight", "}": "BracketRight", "\\": "Backslash", "|": "Backslash", ";": "Semicolon", ":": "Semicolon", "'": "Quote", "\"": "Quote", ",": "Comma", "<": "Comma", ".": "Period", ">": "Period", "/": "Slash", "?": "Slash", "!": "Digit1", "@": "Digit2", "#": "Digit3", "$": "Digit4", "%": "Digit5", "^": "Digit6", "&": "Digit7", "*": "Digit8", "(": "Digit9", ")": "Digit0" };
    return punct[key] || "KeyH";
  }
  return { Backspace: "Backspace", Enter: "Enter", Tab: "Tab", Shift: "ShiftLeft", Control: "ControlLeft", Alt: "AltLeft", Meta: "MetaLeft", CapsLock: "CapsLock", Escape: "Escape", ArrowLeft: "ArrowLeft", ArrowRight: "ArrowRight", ArrowUp: "ArrowUp", ArrowDown: "ArrowDown", Delete: "Delete" }[key] || "";
}

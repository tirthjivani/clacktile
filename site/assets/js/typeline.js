// The typing line over the play view: one long line of plain words that
// moves left as you type, with the caret held still. Only the right key
// moves it on (letters in either case); a wrong key leaves it where it is
// and turns the letter you owe red until you press it. Backspace steps back one. No score,
// no counts, just the feel of words going by under your fingers.
//
// Two spans meet at the caret: what has been typed ends there, what is left
// starts there, its first letter in a span of its own so a miss can mark it. A keystroke moves one letter across, and the line is drawn
// one letter to the right of where it now is and eased back (transform
// only, in ch, so nothing is measured).

const WORDS = (
  "desk key tap soft click warm note line sound river paper light lamp cup tea rain wind leaf tree hill road " +
  "home door room chair book page word ink pen pencil plan idea small quiet calm slow fast bright round square " +
  "wood stone glass metal spring brass thread cloth wool linen bread salt honey milk lemon apple plum pear " +
  "morning noon evening night moon star cloud sky sea shore sand wave boat dock bridge town street corner shop " +
  "market bell clock hour minute day week walk run sit stand rest read write type print send keep fold open " +
  "close begin finish travel return gentle clear simple steady even level smooth crisp dry fresh deep near far"
).split(" ");
const BATCH = 600;   // words to start with, and to add when the end comes near
const AHEAD = 160;   // letters drawn past the caret: well past the right edge
const BEHIND = 80;   // letters kept before it: the left edge has faded them by then
// The character a key types without Shift, by KeyboardEvent.code (keys clicked
// on the drawing have only a code).
const PUNCT = { Space: " ", Minus: "-", Equal: "=", BracketLeft: "[", BracketRight: "]", Backslash: "\\",
  Semicolon: ";", Quote: "'", Comma: ",", Period: ".", Slash: "/", Backquote: "`" };
function charOf(code) {
  if (/^Key[A-Z]$/.test(code)) return code.slice(3).toLowerCase();
  if (/^Digit\d$/.test(code)) return code.slice(5);
  return PUNCT[code] || "";
}

export function typeline(root, { reduced = false } = {}) {
  const track = root.querySelector("[data-tl-track]");
  const done = root.querySelector("[data-tl-done]");
  const next = root.querySelector("[data-tl-next]");
  next.textContent = "";
  const cur = document.createElement("span");
  cur.className = "tl-cur";
  const rest = document.createTextNode("");
  next.append(cur, rest);
  let text = "", pos = 0, last = "";
  let shift = 0, raf = 0, t0 = 0, idle = 0, shown = false;

  const more = () => {
    const out = [];
    for (let i = 0; i < BATCH; i++) {
      let w;
      do w = WORDS[Math.floor(Math.random() * WORDS.length)]; while (w === last);
      out.push(last = w);
    }
    text += (text ? " " : "") + out.join(" ");
  };
  more();

  const paint = () => {
    done.textContent = text.slice(Math.max(0, pos - BEHIND), pos);
    cur.textContent = text[pos];
    rest.data = text.slice(pos + 1, pos + AHEAD);
  };

  // The line eases back from where it was: about 80 ms to settle.
  const draw = () => { track.style.transform = shift ? `translateX(${shift.toFixed(3)}ch)` : ""; };
  const frame = (t) => {
    raf = 0;
    shift *= Math.exp(-Math.max(0, Math.min(50, t - t0)) / 26);
    t0 = t;
    if (Math.abs(shift) < 0.004) shift = 0;
    draw();
    if (shift) raf = requestAnimationFrame(frame);
  };

  const step = (n) => {
    const to = Math.max(0, pos + n);
    root.classList.remove("miss");
    if (to === pos) return;
    shift += to - pos;
    pos = to;
    if (text.length - pos < 2000) more();
    // Far along: drop what is long gone, so the string stays short.
    if (pos > 20000) { text = text.slice(pos - BEHIND); pos = BEHIND; }
    paint();
    // The caret holds still while typing and blinks again once you stop.
    root.classList.add("typing");
    clearTimeout(idle);
    idle = setTimeout(() => root.classList.remove("typing"), 700);
    if (reduced) { shift = 0; draw(); return; }
    // Drawn where it was at once, so the next paint never shows a jump.
    draw();
    if (!raf) { t0 = performance.now(); raf = requestAnimationFrame(frame); }
  };

  // A wrong key: the line stays, and the letter it wants turns red until
  // it is typed (or Backspace steps away from it).
  const miss = () => root.classList.add("miss");
  // Moves on only when ch is the letter at the caret (case aside).
  const type = (ch) => {
    if (ch.toLowerCase() === text[pos].toLowerCase()) { step(1); return true; }
    miss();
    return false;
  };

  paint();
  return {
    /** Shows or hides the line (it slides in from the right, by CSS). */
    show(on) {
      if (on === shown) return;
      shown = on;
      root.classList.toggle("on", on);
    },
    get shown() { return shown; },
    /** A key by its KeyboardEvent.code (keys clicked on the drawing). True when it moved the line on. */
    key(code) {
      if (!shown) return false;
      if (code === "Backspace") { step(-1); return false; }
      const ch = charOf(code);
      return ch ? type(ch) : false;
    },
    /** A key by the character it typed (e.key, or a soft keyboard's text). */
    char(ch) {
      if (!shown || !ch) return false;
      if (ch === "Backspace") { step(-1); return true; }
      if ([...ch].length !== 1) return false;
      return type(ch);
    },
    back() { if (shown) step(-1); },
  };
}

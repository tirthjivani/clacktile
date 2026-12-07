// Clacktile homepage wiring: the playable keyboard, the switch picker and
// cards, the engine and handoff drawings, and the app handoff status.

import * as audio from "./audio.js";
import { Keyboard3D, outlineAt } from "./keyboard.js";
import { TYPEWRITER_KEYS } from "./typewriter.js";
import { bridge } from "./bridge.js";
import { codeFromKey, drawnCode, keyInfo } from "./layout.js";
import { Camera, ISO_PITCH, block, roundRect, projectRing, pathOf, lineOf, bounds } from "./iso.js";
import { reveal, drawn, added, finish } from "./reveal.js";
import { typeline } from "./typeline.js";

const $ = (s, r = document) => r.querySelector(s);
const $$ = (s, r = document) => Array.from(r.querySelectorAll(s));
const NS = "http://www.w3.org/2000/svg";
const svgEl = (tag, attrs = {}, parent) => {
  const n = document.createElementNS(NS, tag);
  for (const k in attrs) n.setAttribute(k, attrs[k]);
  if (parent) parent.appendChild(n);
  return n;
};
const reduced = matchMedia("(prefers-reduced-motion: reduce)").matches;
const clamp = (v, a, b) => Math.max(a, Math.min(b, v));
// Where an element's ink rests, leaving out the hero's entrance (a CSS
// translate on the line itself). The ink is its text, or its children's
// boxes: a paragraph or a row of buttons is often much narrower than its box.
function restRect(n, ink) {
  let r = n.getBoundingClientRect();
  if (ink === "text") { const range = document.createRange(); range.selectNodeContents(n); r = range.getBoundingClientRect(); }
  else if (ink === "children" && n.children.length) r = union(Array.from(n.children, (c) => c.getBoundingClientRect()));
  const t = (getComputedStyle(n).translate || "").split(" ");
  const dx = parseFloat(t[0]) || 0, dy = parseFloat(t[1]) || 0;
  return { left: r.left - dx, top: r.top - dy, right: r.right - dx, bottom: r.bottom - dy, width: r.width, height: r.height };
}
function union(rs) {
  const left = Math.min(...rs.map((r) => r.left)), top = Math.min(...rs.map((r) => r.top));
  const right = Math.max(...rs.map((r) => r.right)), bottom = Math.max(...rs.map((r) => r.bottom));
  return { left, top, right, bottom, width: right - left, height: bottom - top };
}

// Figures scale with their column; their labels should not. --k is the
// rendered size of one viewBox unit, and the CSS divides font sizes by it.
function trackScale(svg) {
  const update = () => {
    const vb = svg.viewBox.baseVal, r = svg.getBoundingClientRect();
    if (!vb || !vb.width || !r.width) return;
    svg.style.setProperty("--k", Math.min(r.width / vb.width, r.height / vb.height || Infinity).toFixed(4));
  };
  new ResizeObserver(update).observe(svg);
  update();
}

// ---------- Presets (from the markup, so the page reads without JS) ----------
const PRESETS = $$("[data-pick]").map((b) => ({
  id: b.dataset.pick,
  name: b.textContent.trim(),
  color: b.style.getPropertyValue("--sw").trim(),
  kind: ($(`.card[data-id="${b.dataset.pick}"] .kind`) || {}).textContent || "",
}));
const presetById = (id) => PRESETS.find((p) => p.id === id) || PRESETS[0];
// The title block keeps one width whichever switch it names.
$(".titleblock").style.setProperty("--tb-name", Math.max(...PRESETS.map((p) => p.name.length)));

// ---------- Keyboard ----------
const stage = $("[data-stage]");
const hero = $(".hero"), pin = $(".hero-pin"), copy = $(".hero-copy"), deck = $(".deck"), nav = $(".nav");
const lineEl = $("[data-typeline]"), line = typeline(lineEl, { reduced });
// The hero shows the keyboard in true isometric beside the headline.
// Scrolling turns it square on, as you see your own keyboard from your
// chair, with a line to type above it and the sound controls under it.
// Narrow screens start more from the front.
const POSE = {
  hero: [{ yaw: -45, pitch: ISO_PITCH }, { yaw: -14, pitch: 54 }],
  play: [{ yaw: 0, pitch: 58 }, { yaw: 0, pitch: 58 }],
};
// While the hero is pinned, this share of its height in scroll turns the
// keyboard into the play view, and this much more holds it there.
const RANGE = 0.46, HOLD = 0.08;
// Without motion the page skips the turn: the play view, under the headline.
// The CSS makes the same choice with the same media query.
let scrub = !reduced;
let geo = null; // measured by measure()
let kb = null;
let lastTyped = null; // the drawn key that last typed on the line

// Lays the hero out for the current window: the two framings, where the
// deck sits, and how far the scroll runs.
function measure() {
  const navH = nav.offsetHeight;
  document.documentElement.style.setProperty("--nav-h", navH + "px");
  const W = pin.clientWidth, H = pin.clientHeight, narrow = W < 760;
  const range = scrub ? Math.round(H * RANGE) : 0, hold = scrub ? Math.round(H * HOLD) : 0;
  hero.style.height = scrub ? H + range + hold + "px" : "";
  // Measure the corner furniture where it rests, not lifted or faded.
  for (const n of $$(".hud", stage).concat($(".stage-hint"))) { n.style.transform = ""; n.style.opacity = ""; n.style.visibility = ""; }
  const s = hero.getBoundingClientRect(), st = stage.getBoundingClientRect();
  // On phones the turn buttons (and the app chip beside them) arrive with the
  // controls, so the hero keyboard can use the whole width under the copy.
  fades = narrow && scrub ? $$(".hud-orbit, .hud-tr", stage) : [];

  // Hero framing. Desktop: the lower right, below and beside the headline,
  // never under its words or the corner controls, whatever the angle.
  // Narrow: everything under the copy.
  let region, avoid = null;
  if (narrow) {
    const top = copy.getBoundingClientRect().bottom - s.top + 14;
    const bottom = fades.length ? H - 12 : H - 56;
    // A very short screen shows the top of the keyboard, as a hint to scroll.
    region = { x: 12, y: top, w: W - 24, h: Math.max(bottom - top, 110) };
  } else {
    region = { x: W * 0.2, y: H * 0.38, w: W * 0.78, h: H * 0.56 };
    // The words' ink, measured against the hero so the rects hold wherever
    // the page is scrolled; the controls, against the stage.
    const pad = (r, dy, m) => ({ x: r.left - st.left - m, y: r.top - dy - m, w: r.width + m * 2, h: r.height + m * 2 });
    const lede = restRect($(".hero .lede"), "text"), cta = restRect($(".hero .cta-row"), "children"), fine = restRect($(".hero-copy .fine"), "text");
    avoid = [pad(lede, s.top, 12), pad(union([cta, fine]), s.top, 12)]
      .concat($$(".hud-orbit, .titleblock", stage).filter((n) => n.offsetParent).map((n) => pad(n.getBoundingClientRect(), st.top, 8)));
  }

  // Play framing: the typing line, the keyboard, the drawing's furniture,
  // then the deck, centred together in the pinned frame.
  lifts = $$(".hud-bl, .titleblock, .hud-orbit, .stage-hint" + (narrow ? ", .hud-tr" : ""), stage);
  const shown = lifts.filter((n) => n.offsetParent);
  const hudTop = Math.min(...shown.map((n) => n.offsetTop)), hudBottom = Math.max(...shown.map((n) => n.offsetTop + n.offsetHeight));
  const hudH = shown.length ? hudBottom - hudTop : 0;
  const pose = POSE.play[narrow ? 1 : 0], ob = outlineAt(pose.yaw, pose.pitch);
  // The dimension line and its label lie on the ground in front, square
  // on: leave that room too, as a share of h.
  const under = (outlineAt(pose.yaw, pose.pitch, true).y1 - ob.y1) / ob.h;
  // The typing line sits clear above the construction line behind it.
  const above = (ob.y0 - outlineAt(pose.yaw, pose.pitch, false, true).y0) / ob.h;
  // Short windows give the machine the height: smaller margins and gaps.
  const deckH = deck.offsetHeight, gap = narrow ? 12 : Math.round(clamp(H * 0.025, 12, 18)), edge = narrow ? 12 : Math.round(clamp(H * 0.035, 14, 28));
  // The typing line: its caret a third of the way into the page's column.
  const lineH = lineEl.offsetHeight, lineGap = narrow ? 8 : Math.round(Math.min(22, H * 0.02));
  const colW = Math.min(W - 40, 1180), caretX = Math.round((W - colW) / 2 + colW * (narrow ? 0.3 : 0.36));
  lineEl.style.setProperty("--caret-x", caretX + "px");
  const band = lineH + lineGap;
  let w = Math.min(W - (narrow ? 24 : 64), 1180), h = w * ob.h / ob.w;
  // Large, with room to breathe: at most about three fifths of the frame.
  const maxH = Math.min(H * 0.62, (H - edge * 2 - band - gap * 2 - hudH - deckH) / (1 + under + above));
  if (h > maxH) { h = Math.max(40, maxH); w = h * ob.w / ob.h; }
  // Centred on desktop. Phones are short of width, not height: the stack
  // hangs just under the nav rather than floating in the middle.
  const spare = H - (band + h * (1 + under + above) + gap + hudH + gap + deckH);
  const top = narrow ? edge + clamp(spare * 0.15, 0, 28) : Math.max(edge, spare / 2);
  const y = top + band + h * above;
  lineEl.style.setProperty("--tl-top", Math.round(top) + "px");
  const deckTop = Math.round(y + h * (1 + under) + gap + hudH + gap);
  deck.style.top = deckTop + "px";
  deck.style.bottom = "auto";

  geo = {
    start: s.top + scrollY - navH, // scroll position where the pin takes hold
    range,
    playY: scrub ? s.top + scrollY - navH + range : pin.getBoundingClientRect().top + scrollY - navH,
    travel: H - deckTop + 16, // the deck starts just below the frame
    lift: shown.length ? hudBottom - (deckTop - gap) : 0, // furniture rides up to sit on the deck
    frames: {
      hero: { ...POSE.hero[narrow ? 1 : 0], region, avoid },
      play: { ...pose, region: { x: (W - w) / 2, y, w, h } },
    },
  };
  lastP = -1;
  if (kb) { kb.refit(); update(); }
}
let lifts = [], fades = [];

let lastP = -1, scrollRaf = 0;
let lineOn = true; // false while the typewriter is on the stage
// Scroll position to framing. Runs once per frame at most.
function update(t) {
  scrollRaf = 0;
  // Within a pixel of either end counts as there: scroll positions round.
  const d = scrollY - geo.start;
  const p = !scrub || !geo.range || d >= geo.range - 1 ? 1 : d <= 0 ? 0 : d / geo.range;
  if (p !== lastP) {
    lastP = p;
    const e = p * p * (3 - 2 * p);
    copy.style.opacity = scrub && p > 0 ? Math.max(0, 1 - p * 1.8).toFixed(3) : "";
    copy.classList.toggle("faded", scrub && p > 0.5);
    deck.style.transform = e < 1 ? `translateY(${((1 - e) * geo.travel).toFixed(1)}px)` : "none";
    const fade = Math.min(1, e * 1.5).toFixed(3);
    deck.style.opacity = fade;
    const lift = e > 0 ? `translateY(${(-e * geo.lift).toFixed(1)}px)` : "";
    for (const n of lifts) n.style.transform = lift;
    for (const n of fades) { n.style.opacity = fade; n.style.visibility = +fade > 0.02 ? "" : "hidden"; }
    kb.setProgress(p);
    // The typing line comes in once the view has landed, and leaves early.
    // The typewriter has its paper instead, so it never shows there.
    if (p >= 0.98 && lineOn) line.show(true);
    else if (p < 0.85 || !lineOn) line.show(false);
  }
  kb.flush(t);
}
addEventListener("scroll", () => { if (!scrollRaf) scrollRaf = requestAnimationFrame(update); }, { passive: true });

measure();
kb = new Keyboard3D($("[data-kb]"), {
  reducedMotion: reduced,
  frames: () => geo.frames,
  onKey: (code, dir) => {
    hideHint();
    audio.press(code, dir);
    // A key clicked on the drawing types on the line too; a press a scroll
    // took back is taken back there as well.
    if (dir === "down") lastTyped = line.key(code) ? code : null;
    else if (dir === "cancel" && lastTyped === code && code !== "Backspace") { line.back(); lastTyped = null; }
  },
});
update();
new ResizeObserver(() => measure()).observe(pin);
document.fonts?.ready.then(() => measure());
matchMedia("(prefers-reduced-motion: reduce)").addEventListener?.("change", (m) => { scrub = !m.matches; measure(); });

// "Play" lands on the play framing: the keyboard with its controls.
function toPlay(smooth) {
  scrollTo({ top: geo.playY, behavior: smooth && !reduced ? "smooth" : "instant" });
}
$$('a[href="#play"]').forEach((a) => a.addEventListener("click", (e) => {
  e.preventDefault();
  toPlay(true);
  if (location.hash !== "#play") history.pushState(null, "", "#play");
  letGo(e);
}));
addEventListener("hashchange", () => { if (location.hash === "#play") toPlay(true); });
if (location.hash === "#play") { requestAnimationFrame(() => toPlay(false)); addEventListener("load", () => toPlay(false), { once: true }); }
// Tabbing into the controls before they have risen brings them up.
deck.addEventListener("focusin", (e) => { if (scrub && lastP < 1 && e.target.matches(":focus-visible")) toPlay(true); });

let stageVisible = false;
new IntersectionObserver((entries) => {
  for (const e of entries) stageVisible = e.isIntersecting && e.intersectionRatio > 0.15;
  // The caret blinks only while it can be seen.
  lineEl.classList.toggle("live", stageVisible);
}, { threshold: [0, 0.15, 0.4] }).observe(stage);

// Entrance once the keyboard is on screen, then a silent "clacktile" typed on
// the drawing as a hint that the keys are live.
let introduced = false;
new IntersectionObserver((entries, obs) => {
  if (introduced || !entries.some((e) => e.isIntersecting)) return;
  introduced = true;
  obs.disconnect();
  kb.intro().then(() => {
    setTimeout(() => { if (!interacted) kb.ghostType("clacktile", 105); }, 350);
    setTimeout(() => { if (!interacted) $("[data-hint]").classList.add("show"); }, 1600);
  });
}, { threshold: 0.25 }).observe(stage);

let interacted = false;
function hideHint() {
  interacted = true;
  stage.classList.add("played");
  $("[data-hint]").classList.remove("show");
}

// Orbit without dragging (WCAG 2.5.7): buttons turn and tilt the drawing in
// steps, each the same way as dragging toward its arrow.
$$("[data-orbit]").forEach((b) => b.addEventListener("click", (e) => {
  const step = +b.dataset.orbit;
  if (step === 0) kb.reset(); else kb.orbitBy(-step * 12);
  letGo(e);
}));
$$("[data-tilt]").forEach((b) => b.addEventListener("click", (e) => { kb.orbitBy(0, -b.dataset.tilt * 10); letGo(e); }));

// ---------- Physical keyboard ----------
const held = new Set();
const typebox = $("[data-typebox]");
let lastKeyEventAt = 0;

// Only fields that take text keep the keys to themselves. A checkbox, a
// slider or a button with focus still lets letters play.
const TEXT_TYPES = /^(text|search|email|url|tel|password|number|date|datetime-local|month|week|time)$/;
function isTypingElsewhere(t) {
  if (!t || t === typebox) return false;
  if (t.isContentEditable || /^(TEXTAREA|SELECT)$/.test(t.tagName)) return true;
  return t.tagName === "INPUT" && TEXT_TYPES.test(t.type);
}

// The keys a focused control uses itself: Enter on a link, Space or Enter on
// a button, Space on a checkbox, arrows and paging on the slider. They work
// the control and make no sound.
function ownKey(t, code) {
  if (!t || t === typebox || !t.tagName) return false;
  const enter = code === "Enter" || code === "NumpadEnter";
  if (t.tagName === "INPUT" && t.type === "range") return /^(Arrow|Home|End|Page)/.test(code);
  if (t.tagName === "INPUT") return code === "Space" || (enter && t.type !== "checkbox");
  if (/^(BUTTON|SUMMARY)$/.test(t.tagName) || t.getAttribute("role") === "button") return code === "Space" || enter;
  if (t.tagName === "A") return enter;
  return false;
}

// After a mouse or touch press, a control lets go of focus, so the next keys
// play instead of pressing it again. Keyboard users keep their place.
function letGo(e) {
  const n = e.currentTarget;
  if (e.detail > 0 && n === document.activeElement) n.blur();
}

window.addEventListener("keydown", (e) => {
  const t = e.composedPath()[0] || e.target;
  if (isTypingElsewhere(t)) return;
  // The page plays while its keyboard is in view. While the Mac app is
  // linked and keeping quiet for us, it plays everywhere on the page, or
  // keys would make no sound at all.
  if (!stageVisible && t !== typebox && !bridge.state.quiet) return;
  const code = e.code || codeFromKey(e.key);
  if (!code || e.isComposing) return;
  // Tab moves focus, and a focused control keeps its own keys: neither plays.
  if (code === "Tab" || ownKey(t, code)) return;
  lastKeyEventAt = performance.now();
  // Keys that would scroll or search the page play instead, while the
  // keyboard is in view. Shortcuts pass through.
  const bare = !e.metaKey && !e.ctrlKey && !e.altKey;
  if (stageVisible && bare && t !== typebox && /^(Space|Arrow(Up|Down|Left|Right)|Quote|Slash|Backspace)$/.test(code)) e.preventDefault();
  if (e.repeat) return;
  const d = drawnCode(code);
  // macOS sends no key-up for a key released while Command is held, so a
  // Command shortcut is played as a tap rather than held.
  if (e.metaKey && !/^(Meta|Shift|Alt|Control|CapsLock|Fn)/.test(code)) {
    hideHint();
    audio.press(code, "down");
    if (d) kb.down(d, "key", { print: false });
    setTimeout(() => { audio.press(code, "up"); if (d) kb.up(d, "key"); }, 80);
    return;
  }
  if (held.has(code)) return;
  held.add(code);
  hideHint();
  audio.press(code, "down");
  // The line takes printable keys (and Backspace), never shortcuts, and
  // only while it can be seen.
  if (bare && stageVisible) {
    if (code === "Backspace") line.char("Backspace");
    // One character typed is one step. A dead key (an accent waiting for its
    // letter) or an unknown key is still a printable key: go by its code.
    else if (e.key && [...e.key].length === 1) line.char(e.key);
    else line.key(code);
  }
  // A Ctrl or Alt shortcut moves the key but prints nothing on the typewriter.
  if (d) kb.down(d, "key", { print: bare });
});

window.addEventListener("keyup", (e) => {
  const code = e.code || codeFromKey(e.key);
  if (!held.has(code)) return;
  held.delete(code);
  audio.press(code, "up");
  const d = drawnCode(code);
  if (d) kb.up(d, "key");
  // macOS swallows other key-ups while Command is held.
  if (code.startsWith("Meta")) releaseAll();
});
window.addEventListener("blur", releaseAll);
document.addEventListener("visibilitychange", () => { if (document.hidden) releaseAll(); });
function releaseAll() {
  for (const c of held) { const d = drawnCode(c); if (d) kb.up(d, "key"); }
  held.clear();
}

// Soft keyboards that send no usable keydown: sound the text as it arrives.
typebox.addEventListener("input", (e) => {
  if (typebox.value.length > 400) typebox.value = typebox.value.slice(-200);
  if (performance.now() - lastKeyEventAt < 60) return;
  let code = "";
  if (e.inputType === "deleteContentBackward") code = "Backspace";
  else if (e.inputType === "insertLineBreak") code = "Enter";
  else if (e.data) code = codeFromKey(e.data.slice(-1));
  if (!code) return;
  hideHint();
  audio.press(code, "down");
  if (stageVisible) line.char(code === "Backspace" ? "Backspace" : e.data ? e.data.slice(-1) : "");
  const d = drawnCode(code);
  if (d) kb.down(d, "key");
  setTimeout(() => { audio.press(code, "up"); if (d) kb.up(d, "key"); }, 80);
});
$("[data-type-btn]").addEventListener("click", () => {
  audio.ensureContext();
  typebox.focus({ preventScroll: true });
  toPlay(true);
});

// ---------- Readout (bottom-left of the stage) ----------
const ro = Object.fromEntries($$("[data-ro]").map((n) => [n.dataset.ro, n]));
const panDot = $("[data-pan]");
const LABEL = { Space: "space", Backspace: "delete", Enter: "return", MetaLeft: "cmd", MetaRight: "cmd", AltLeft: "opt", AltRight: "opt", ControlLeft: "ctrl", ControlRight: "ctrl", ShiftLeft: "shift", ShiftRight: "shift", CapsLock: "caps", Escape: "esc", Power: "power", Fn: "fn" };
const keyLabel = (code) => LABEL[code] || code.replace(/^(Key|Digit)/, "").replace(/^Arrow/, "arrow ").replace(/(Left|Right)$/, "").toLowerCase();

audio.on((e) => {
  if (e.type === "trigger" && e.dir === "down") {
    ro.key.textContent = keyLabel(e.code);
    const info = keyInfo(e.code);
    ro.cls.textContent = info ? info.cls : "–";
    const pan = audio.opts.spatial ? (e.x * 2 - 1) * audio.STEREO : 0;
    panDot.style.left = (50 + pan * 100) + "%";
    if (e.voice) ro.voice.textContent = `${e.voice.variant}/${e.voice.variants} · ${e.voice.rate >= 1 ? "+" : "−"}${Math.abs((e.voice.rate - 1) * 100).toFixed(1)}%`;
  }
  if (e.type === "select") syncSelection(e.id);
  if (e.type === "preview") {
    $$(`.card [data-preview]`).forEach((b) => {
      const on = e.playing && b.closest(".card").dataset.id === e.id;
      b.setAttribute("aria-pressed", String(on));
    });
  }
});

// ---------- Switch picker + cards ----------
const picks = $$("[data-pick]");
const cards = $$(".card");

function syncSelection(id) {
  const p = presetById(id);
  picks.forEach((b) => {
    const on = b.dataset.pick === id;
    b.setAttribute("aria-checked", String(on));
    b.tabIndex = on ? 0 : -1;
  });
  cards.forEach((c) => {
    const on = c.dataset.id === id;
    c.classList.toggle("on", on);
    const use = $("[data-use]", c);
    $(".use-label", use).textContent = on ? "In use" : "Use";
    use.setAttribute("aria-disabled", String(on)); // stays focusable: focus is never dropped
  });
  $('[data-tb="name"]').textContent = p.name;
  $('[data-tb="kind"]').textContent = p.kind;
  document.documentElement.style.setProperty("--sw", p.color);
  kb.setColor(p.color);
  // The Typewriter switch brings its own machine onto the stage. The first
  // pick of the page shows it at once; later picks crossfade.
  const machine = id === "typewriter" ? "typewriter" : "keyboard";
  kb.setModel(machine, { instant: !synced });
  synced = true;
  lineOn = machine === "keyboard";
  line.show(lineOn && lastP >= 0.98);
  $('[data-tb="fig"]').textContent = FIG[machine];
  $("[data-machine]").textContent = machine;
}
let synced = false;
const FIG = { keyboard: "01 · Clacktile ANSI, 78 keys", typewriter: `01 · Typewriter, ${TYPEWRITER_KEYS} keys` };

function choose(id, audition = true) {
  audio.ensureContext();
  hideHint();
  if (id === audio.getCurrent()) return; // already the one in use
  audio.select(id, { audition });
  if (audition) setTimeout(() => kb.ghostType("fj ", 110), 0);
}

picks.forEach((b) => {
  b.addEventListener("click", () => choose(b.dataset.pick));
  b.addEventListener("pointerenter", () => audio.loadPreset(b.dataset.pick).catch(() => {}), { passive: true });
});
$(".picker").addEventListener("keydown", (e) => {
  const i = picks.indexOf(document.activeElement);
  if (i < 0) return;
  let j = -1;
  if (e.key === "ArrowRight" || e.key === "ArrowDown") j = (i + 1) % picks.length;
  if (e.key === "ArrowLeft" || e.key === "ArrowUp") j = (i - 1 + picks.length) % picks.length;
  if (j < 0) return;
  e.preventDefault();
  e.stopPropagation();
  picks[j].focus();
  picks[j].click();
});
cards.forEach((c) => {
  $("[data-use]", c).addEventListener("click", () => { if (audio.getCurrent() !== c.dataset.id) choose(c.dataset.id); });
  $("[data-preview]", c).addEventListener("click", () => audio.togglePreview(c.dataset.id));
  c.addEventListener("pointerenter", () => audio.loadPreset(c.dataset.id).catch(() => {}), { passive: true });
});

// Controls
const vol = $("[data-volume]");
vol.addEventListener("input", () => audio.setVolume(vol.value / 100));
vol.addEventListener("change", () => audio.playKeys(["KeyG"]));
audio.setVolume(vol.value / 100);
$$("[data-opt]").forEach((cb) => cb.addEventListener("change", () => {
  audio.opts[cb.dataset.opt] = cb.checked;
  audio.playKeys(["KeyA", "KeyL", "KeyK"], 90);
}));
// A switch, a box or the slider used with the mouse or a finger hands focus
// back to the page once the click is done, so typing goes on playing.
addEventListener("pointerup", () => setTimeout(() => {
  const a = document.activeElement;
  if (a && a !== typebox && deck.contains(a)) a.blur();
}), true);

audio.select("creamy");

// ---------- Card drawings: an exploded switch per card ----------
function drawSwitch(svg, card) {
  const cam = new Camera({ scale: 30 });
  const box = bounds(cam, [[0, 0, 0], [1, 0, 0], [0, 1, 0], [1, 1, 0], [0, 0, 1.7], [1, 1, 1.7], [0, 1, 1.7], [1, 0, 1.7]]);
  svg.setAttribute("viewBox", `${box.x0 - 4} ${box.y0 - 4} ${box.w + 8} ${box.h + 8}`);
  const gH = svgEl("g", { class: "housing" }, svg);
  const h = block(cam, { x0: 0.12, y0: 0.12, x1: 0.88, y1: 0.88, z0: 0, h: 0.34, r: 0.06, taper: 0.06 });
  svgEl("path", { class: "body", d: h.body }, gH);
  svgEl("path", { class: "top", d: h.top }, gH);
  const axis = svgEl("path", { class: "axis", d: lineOf(cam.project(0.5, 0.5, 0.34), cam.project(0.5, 0.5, 1.2)) }, svg);
  const stem = svgEl("path", { class: "stem" }, svg);
  const gC = svgEl("g", { class: "cap" }, svg);
  const cb = svgEl("path", { class: "body" }, gC), ct = svgEl("path", { class: "top" }, gC), cr = svgEl("path", { class: "ridge" }, gC), cd = svgEl("path", { class: "dish" }, gC);
  let z = 1.05, target = 1.05, v = 0, raf = 0, last = 0;
  const paint = () => {
    const sz = 0.34 + (z - 0.42) * 0.3 + 0.1;
    stem.setAttribute("d",
      lineOf(cam.project(0.38, 0.5, sz), cam.project(0.62, 0.5, sz)) +
      lineOf(cam.project(0.5, 0.38, sz), cam.project(0.5, 0.62, sz)) +
      lineOf(cam.project(0.5, 0.5, 0.34), cam.project(0.5, 0.5, sz)));
    const c = block(cam, { x0: 0, y0: 0, x1: 1, y1: 1, z0: z, h: 0.5, r: 0.12, rTop: 0.1, taper: 0.14, dish: 0.08 });
    cb.setAttribute("d", c.body); ct.setAttribute("d", c.top); cr.setAttribute("d", c.ridge); cd.setAttribute("d", c.dish);
    axis.style.opacity = Math.max(0, Math.min(1, (z - 0.45) * 2)).toFixed(2);
  };
  const step = (t) => {
    raf = 0;
    const dt = Math.min(0.05, (t - (last || t)) / 1000) || 1 / 60;
    last = t;
    const k = 520, c = 2 * Math.sqrt(k) * 0.55;
    v += (k * (target - z) - c * v) * dt; z += v * dt;
    if (Math.abs(target - z) < 0.001 && Math.abs(v) < 0.005) { z = target; v = 0; last = 0; }
    else raf = requestAnimationFrame(step);
    paint();
  };
  const go = (t) => { target = t; if (reduced) { z = t; paint(); return; } if (!raf) raf = requestAnimationFrame(step); };
  card.addEventListener("pointerenter", () => go(0.42));
  card.addEventListener("pointerleave", () => go(card.classList.contains("on") ? 0.6 : 1.05));
  new MutationObserver(() => go(card.classList.contains("on") ? 0.6 : 1.05)).observe(card, { attributes: true, attributeFilter: ["class"] });
  paint();
}

// The real waveform of each switch: peak envelope of its first key-down.
async function drawWave(svg, id) {
  const W = 300, H = 56, mid = H / 2;
  svg.setAttribute("viewBox", `0 0 ${W} ${H + 3}`);
  svg.setAttribute("preserveAspectRatio", "none");
  const defs = svgEl("defs", {}, svg);
  if (!document.getElementById("wave-hatch")) {
    const pat = svgEl("pattern", { id: "wave-hatch", width: 4, height: 4, patternUnits: "userSpaceOnUse", patternTransform: "rotate(60)" }, defs);
    svgEl("line", { x1: 0, y1: 0, x2: 0, y2: 4, stroke: "rgba(255,255,255,.16)", "stroke-width": 1 }, pat);
  }
  svgEl("path", { class: "base", d: `M0 ${mid}H${W}` }, svg);
  for (const x of [0, W / 2, W]) svgEl("path", { class: "tick", d: `M${x} ${H - 2}V${H + 2}` }, svg);
  added(svg); // the card may have started drawing already
  // Tick labels live in HTML: the line art stretches to the card, text must not.
  if (!svg.nextElementSibling || !svg.nextElementSibling.classList.contains("wave-axis")) {
    const axis = document.createElement("div");
    axis.className = "wave-axis";
    axis.setAttribute("aria-hidden", "true");
    axis.innerHTML = "<span>0</span><span>25</span><span>50 ms</span>";
    svg.after(axis);
  }
  try {
    const env = (await audio.envelope(id, 120, 0.05)).map((v) => Math.sqrt(v)); // √ shows the tail
    const n = env.length, amp = (mid - 3);
    const xs = (i) => (i / (n - 1)) * W;
    const top = env.map((v, i) => [xs(i), mid - Math.max(0.3, v * amp)]);
    const bot = env.map((v, i) => [xs(i), mid + Math.max(0.3, v * amp)]).reverse();
    svgEl("path", { class: "fillhatch", d: pathOf(top.concat(bot)) }, svg);
    // Both edges run left to right, so the wave draws in from its attack.
    svgEl("path", { class: "env", d: pathOf(top, false) + pathOf(bot.slice().reverse(), false) }, svg);
    added(svg); // the wave can arrive after the card has drawn itself
  } catch (_) { /* the line stays flat; the sound itself still plays */ }
}

const cardObserver = new IntersectionObserver((entries, obs) => {
  for (const e of entries) {
    if (!e.isIntersecting) continue;
    obs.unobserve(e.target);
    drawWave($(".wave", e.target), e.target.dataset.id);
  }
}, { rootMargin: "200px" });
cards.forEach((c) => { drawSwitch($(".cap-fig", c), c); cardObserver.observe(c); });

// ---------- Engine: exploded layer stack ----------
(function engine() {
  const svg = $("[data-stack]");
  const items = $$(".layers li");
  const cam = new Camera({ scale: 30 });
  const W = 4.6, D = 3.2, T = 0.16, GAPZ = 1.85, N = 5;
  const zOf = (i) => (N - 1 - i) * GAPZ; // layer 0 (key press) on top
  const all = [];
  for (let i = 0; i < N; i++) all.push([0, 0, zOf(i)], [W, 0, zOf(i)], [0, D, zOf(i)], [W, D, zOf(i)], [0, 0, zOf(i) + T]);
  const b = bounds(cam, all);
  const labelX = b.x1 + 26;
  svg.setAttribute("viewBox", `${(b.x0 - 6).toFixed(1)} ${(b.y0 - 34).toFixed(1)} ${(labelX - b.x0 + 150).toFixed(1)} ${(b.h + 58).toFixed(1)}`);
  const cx = W / 2, cy = D / 2;
  const names = ["Key press", "Event tap", "Trigger queue", "C mixer", "Core Audio"];
  const decos = [
    (z) => block(cam, { x0: cx - 0.5, y0: cy - 0.5, x1: cx + 0.5, y1: cy + 0.5, z0: z, h: 0.32, r: 0.1, rTop: 0.08, taper: 0.12 }),
    (z) => ({ line: lineOf(cam.project(0.45, cy, z), cam.project(W - 0.45, cy, z)) + lineOf(cam.project(cx, 0.45, z), cam.project(cx, D - 0.45, z)) + pathOf(projectRing(cam, roundRect(cx - 0.4, cy - 0.4, cx + 0.4, cy + 0.4, 0.4), z)) }),
    (z) => ({ line: Array.from({ length: 8 }, (_, k) => pathOf(projectRing(cam, roundRect(0.4 + k * 0.48, cy - 0.28, 0.4 + k * 0.48 + 0.34, cy + 0.28, 0.06), z))).join("") }),
    (z) => ({ line: pathOf(Array.from({ length: 49 }, (_, k) => cam.project(0.4 + k * (W - 0.8) / 48, cy + Math.sin(k * 0.9) * 0.9 * Math.exp(-k / 14), z)), false) }),
    (z) => ({ line: [0.45, 0.85, 1.25].map((r) => pathOf(projectRing(cam, roundRect(cx - r, cy - r * 0.7, cx + r, cy + r * 0.7, r * 0.7), z))).join("") }),
  ];
  // Paint bottom-up: a higher plate hides the ones below it.
  const plates = new Array(N), labels = new Array(N), leaders = new Array(N), gaps = new Array(N);
  for (let i = N - 1; i >= 0; i--) {
    const z = zOf(i);
    const g = svgEl("g", { class: "plate" }, svg);
    const p = block(cam, { x0: 0, y0: 0, x1: W, y1: D, z0: z, h: T, r: 0.22 });
    svgEl("path", { class: "body", d: p.body }, g);
    svgEl("path", { class: "top", d: p.top }, g);
    svgEl("path", { class: "ridge", d: p.ridge }, g);
    const d = decos[i](z + T);
    if (d.line) svgEl("path", { class: "deco", d: d.line }, g);
    else { svgEl("path", { class: "body", d: d.body }, g); svgEl("path", { class: "top", d: d.top }, g); svgEl("path", { class: "deco", d: d.dish + d.ridge }, g); }
    // The signal's path up to the next plate, drawn above this one.
    const gap = svgEl("g", {}, svg);
    if (i > 0) svgEl("path", { class: "axis", d: lineOf(cam.project(cx, cy, z + T), cam.project(cx, cy, zOf(i - 1))) }, gap);
    else svgEl("path", { class: "axis", d: lineOf(cam.project(cx, cy, z + T + 0.4), cam.project(cx, cy, z + T + 1.4)) }, gap);
    const anchor = cam.project(W, D, z + T); // the right corner: never hidden by the plate above
    leaders[i] = svgEl("path", { class: "leader", d: `M${anchor[0].toFixed(1)} ${anchor[1].toFixed(1)}H${labelX - 8}` }, svg);
    const t = svgEl("text", { x: labelX, y: (anchor[1] + 4).toFixed(1) }, svg);
    t.textContent = `0${i + 1}  ${names[i]}`;
    plates[i] = g; labels[i] = t; gaps[i] = gap;
  }
  const pulse = svgEl("path", { class: "pulse" });
  let lit = -1, t0 = 0, running = false, slot = null;
  const setLit = (i) => {
    if (i === lit) return;
    lit = i;
    plates.forEach((g, k) => g.classList.toggle("lit", k === i));
    labels.forEach((t, k) => t.classList.toggle("lit", k === i));
    leaders.forEach((l, k) => l.classList.toggle("lit", k === i));
    items.forEach((li, k) => li.classList.toggle("lit", k === i));
  };
  const frame = (t) => {
    if (!running) return;
    if (!t0) t0 = t;
    const period = 3000, a = ((t - t0) % period) / period;
    const zTop = zOf(0) + T + 1.4, zBot = zOf(N - 1) + T;
    const travel = Math.min(1, a / 0.82);
    const z = zTop + (zBot - zTop) * travel;
    const [px, py] = cam.project(cx, cy, z);
    pulse.setAttribute("d", `M${(px - 4).toFixed(1)} ${py.toFixed(1)}a4 4 0 1 0 8 0a4 4 0 1 0 -8 0`);
    pulse.style.opacity = a > 0.9 ? "0" : "1";
    // Sit the dot in the right gap so the plate above hides... nothing: it is
    // drawn just above the plate it is falling toward.
    let below = N - 1;
    for (let i = 0; i < N; i++) if (zOf(i) + T <= z + 1e-6) { below = i; break; }
    if (slot !== below) { slot = below; gaps[below].appendChild(pulse); }
    let idx = -1;
    for (let i = 0; i < N; i++) if (z - (zOf(i) + T) < 0.75 && z - (zOf(i) + T) > -0.05) idx = i;
    if (a > 0.82) idx = N - 1;
    setLit(idx);
    requestAnimationFrame(frame);
  };
  trackScale(svg);
  if (reduced) { setLit(N - 1); return; }
  // The pulse starts once the stack has drawn itself.
  drawn(svg).then(() => new IntersectionObserver((es) => {
    const vis = es.some((e) => e.isIntersecting);
    if (vis && !running) { running = true; t0 = 0; requestAnimationFrame(frame); }
    if (!vis) running = false;
  }).observe(svg));
})();

// ---------- Handoff drawing ----------
const linkFig = (function handoffFig() {
  const svg = $("[data-link-fig]");
  const cam = new Camera({ scale: 30 });
  const B = { x0: 0, y0: 0, x1: 4.6, y1: 3.2 }, A = { x0: 6.6, y0: 1.2, x1: 8.6, y1: 3.2 };
  const b = bounds(cam, [[B.x0, B.y0, 0], [A.x1, B.y0, 0], [B.x0, A.y1 + 0.6, 0], [A.x1, A.y1 + 0.6, 0], [B.x0, B.y0, 0.6], [A.x1, A.y0, 1.0]]);
  svg.setAttribute("viewBox", `${(b.x0 - 14).toFixed(1)} ${(b.y0 - 40).toFixed(1)} ${(b.w + 28).toFixed(1)} ${(b.h + 70).toFixed(1)}`);
  let grid = "";
  for (let i = -2; i <= 11; i++) grid += lineOf(cam.project(i, -2, 0), cam.project(i, 5.6, 0));
  for (let j = -2; j <= 6; j++) grid += lineOf(cam.project(-2, j, 0), cam.project(10.6, j, 0));
  // Fade the grid (only the grid) toward the figure's edges.
  const defs = svgEl("defs", {}, svg);
  const rg = svgEl("radialGradient", { id: "lf-fade", cx: "50%", cy: "55%", r: "55%" }, defs);
  svgEl("stop", { offset: "0.45", "stop-color": "#fff" }, rg);
  svgEl("stop", { offset: "1", "stop-color": "#fff", "stop-opacity": "0" }, rg);
  const mask = svgEl("mask", { id: "lf-mask", maskContentUnits: "objectBoundingBox" }, defs);
  svgEl("rect", { width: 1, height: 1, fill: "url(#lf-fade)" }, mask);
  svgEl("path", { class: "grid", d: grid, mask: "url(#lf-mask)" }, svg);
  // The wire: a dashed curve on the ground between the two tiles.
  const wirePts = [];
  for (let k = 0; k <= 40; k++) {
    const t = k / 40, x = B.x1 + t * (A.x0 - B.x1), y = 1.6 + Math.sin(t * Math.PI) * 1.4 + t * 0.6;
    wirePts.push(cam.project(x, y, 0));
  }
  const wire = svgEl("path", { class: "wire", d: pathOf(wirePts, false) }, svg);
  // Browser tile: a window with a tiny keyboard on it.
  const gB = svgEl("g", { class: "tile" }, svg);
  const zt = 0.28;
  const tb = block(cam, { ...B, z0: 0, h: zt, r: 0.2 });
  svgEl("path", { class: "body", d: tb.body }, gB);
  svgEl("path", { class: "top", d: tb.top }, gB);
  svgEl("path", { class: "ridge", d: tb.ridge }, gB);
  let deco = lineOf(cam.project(0.12, 0.6, zt), cam.project(B.x1 - 0.12, 0.6, zt));
  for (const dx of [0.35, 0.62, 0.89]) deco += pathOf(projectRing(cam, roundRect(dx - 0.09, 0.21, dx + 0.09, 0.39, 0.09), zt));
  deco += pathOf(projectRing(cam, roundRect(1.3, 0.2, 3.9, 0.42, 0.11), zt));
  for (let r = 0; r < 3; r++) for (let c = 0; c < 9; c++) {
    const x = 0.4 + c * 0.43, y = 1.05 + r * 0.43;
    deco += pathOf(projectRing(cam, roundRect(x, y, x + 0.35, y + 0.35, 0.06), zt));
  }
  deco += pathOf(projectRing(cam, roundRect(1.25, 2.4, 3.3, 2.75, 0.08), zt));
  svgEl("path", { class: "deco", d: deco }, gB);
  // App tile: the mark itself, standing on a pad.
  const gA = svgEl("g", { class: "tile app" }, svg);
  const pad = block(cam, { ...A, z0: 0, h: 0.16, r: 0.3 });
  svgEl("path", { class: "body", d: pad.body }, gA);
  svgEl("path", { class: "top", d: pad.top }, gA);
  const cap = block(cam, { x0: A.x0 + 0.42, y0: A.y0 + 0.42, x1: A.x1 - 0.42, y1: A.y1 - 0.42, z0: 0.16, h: 0.6, r: 0.16, rTop: 0.12, taper: 0.18, dish: 0.1 });
  const gc = svgEl("g", { class: "tile" }, gA);
  svgEl("path", { class: "body", d: cap.body }, gc);
  svgEl("path", { class: "top", d: cap.top }, gc);
  svgEl("path", { class: "ridge", d: cap.ridge }, gc);
  svgEl("path", { class: "deco", d: cap.dish }, gc);
  // Callouts: short leaders to flat labels, like a drawing's annotations.
  const callout = (from, dx, dy, text, cls = "") => {
    const p = cam.project(...from);
    const q = [p[0] + dx, p[1] + dy];
    svgEl("path", { class: "callout", d: lineOf(p, q) + `M${q[0].toFixed(1)} ${q[1].toFixed(1)}h${dx < 0 ? -8 : 8}` }, svg);
    const t = svgEl("text", { x: (q[0] + (dx < 0 ? -11 : 11)).toFixed(1), y: (q[1] + 2).toFixed(1), "text-anchor": dx < 0 ? "end" : "start", class: cls }, svg);
    t.textContent = text;
    return t;
  };
  callout([2.6, 0.1, zt], 10, -46, "this page", "big");
  callout([A.x0 + 0.55, A.y0 + 0.55, 0.76], -6, -24, "Clacktile.app", "big");
  const mid = (A.x0 + B.x1) / 2;
  // Below the browser tile, clear of both tiles.
  const wp = cam.project(mid + 0.4, 3.45, 0), tileBox = bounds(cam, [[B.x0, B.y0, 0], [B.x1, B.y0, 0], [B.x0, B.y1, 0], [B.x1, B.y1, 0]]);
  const tag = callout([mid + 0.4, 3.45, 0], -8, tileBox.y1 + 14 - wp[1], "127.0.0.1 · loopback only");
  trackScale(svg);
  return {
    set(stateName, quiet) {
      wire.classList.toggle("on", stateName === "linked");
      gA.classList.toggle("lit", stateName === "linked");
      tag.textContent = stateName === "linked" ? (quiet ? "127.0.0.1 · app quiet" : "127.0.0.1 · linked") : "127.0.0.1 · loopback only";
    },
  };
})();

// ---------- Handoff status ----------
const bridgeBox = $("[data-bridge]"), bridgeText = $("[data-bridge-text]");
const chip = $("[data-bridge-chip]");
const hand = $("[data-handoff]"), handText = $("[data-handoff-text]"), handBtn = $("[data-handoff-link]");
const COPY = {
  unsupported: ["Clacktile is a Mac app. Nothing to link here.", null],
  idle: ["Checking for the app…", null],
  checking: ["Looking for Clacktile…", "Linking…"],
  "needs-link": ["Running Clacktile? Link it so it stays quiet here.", "Link the app"],
  waiting: ["Allow access in your browser's prompt, then try again.", "Try again"],
  absent: ["No answer from Clacktile. It may be closed or out of date.", "Try again"],
  safari: ["Safari may block this. Hear keys twice? Pause Clacktile with ⌘E.", "Try again"],
  denied: ["Your browser blocked access. Allow it in site settings and this page links on its own.", "Try again"],
};
bridge.on((s) => {
  const linked = s.status === "linked";
  let [text, btn] = linked ? [s.quiet ? "Linked. Clacktile is quiet while you play." : "Linked to Clacktile.", null] : COPY[s.status] || COPY.idle;
  if (s.status === "absent" && s.autoRetry) text += " This page checks again when you're back.";
  // Never strand keyboard focus on a button that is about to disappear.
  if (document.activeElement === handBtn && !btn) handText.focus({ preventScroll: true });
  // Stage corner: only once the app is found. Most visitors do not run it,
  // and linking, prompts and failures are explained in the Handoff section.
  bridgeBox.hidden = !linked;
  bridgeBox.dataset.state = s.status;
  bridgeText.textContent = linked ? (s.quiet ? "App muted here" : "App linked") : "";
  chip.hidden = !(linked && s.quiet);
  chip.textContent = "app muted";
  hand.dataset.state = s.status;
  if (handText.textContent !== text) handText.textContent = text;
  handBtn.hidden = !btn;
  if (btn) handBtn.textContent = btn;
  handBtn.setAttribute("aria-disabled", String(s.status === "checking"));
  linkFig.set(s.status, s.quiet);
});
handBtn.addEventListener("click", () => bridge.link());
bridge.start();

// ---------- The closer's keycap: it is a key, so it clacks ----------
{
  const key = $("[data-closer-key]");
  let down = false, pending = null;
  const press = () => { if (down) return; down = true; finish($(".closer-mark", key)); key.classList.add("down"); audio.ensureContext(); audio.press("Space", "down"); };
  const release = (quiet) => { if (!down) return; down = false; key.classList.remove("down"); audio.press("Space", quiet === true ? "cancel" : "up"); };
  const drop = () => { if (pending) { clearTimeout(pending.timer); pending = null; } };
  key.addEventListener("pointerdown", (e) => {
    if (e.pointerType === "touch") {
      // A finger may be starting a scroll: like the keys up top, wait a
      // moment before pressing, and never press for a swipe.
      pending = { x: e.clientX, y: e.clientY, timer: setTimeout(() => { pending = null; press(); }, 110) };
      return;
    }
    e.preventDefault();
    press();
  });
  key.addEventListener("pointermove", (e) => { if (pending && Math.hypot(e.clientX - pending.x, e.clientY - pending.y) > 8) drop(); });
  key.addEventListener("pointerup", () => {
    if (pending) { drop(); press(); setTimeout(release, 90); } // a quick tap
    else release();
  });
  key.addEventListener("pointercancel", () => { drop(); release(true); }); // the page scrolled
  key.addEventListener("pointerleave", release);
  key.addEventListener("click", (e) => { if (e.detail === 0) { press(); setTimeout(release, 90); } }); // keyboard activation
}

// Narrow screens scroll the nav sideways: keep the focused link in view.
document.querySelector(".nav nav")?.addEventListener("focusin", (e) => e.target.scrollIntoView?.({ inline: "center", block: "nearest" }));

// ---------- Reveal on scroll ----------
// Text rises in as it arrives; the drawings draw themselves. The hero's
// headline enters by CSS, and the playable keyboard has its own entrance.
reveal($$(".sec-head > :not(.layers), .layers > li, .cards > .card, .stats > li, .feature-grid > li, .handoff-status, .fineprint > li, .faq-list > details, .closer-inner > *, .footer-brand > *"));
reveal($$(".cap-fig, .wave, [data-stack], [data-link-fig]"), { draw: true });
reveal($$(".feature-grid svg, .closer-mark"), { draw: true, inMarkup: true });

// Hook for automated checks (no effect on the page).
window.__clacktile = { audio, kb, bridge, line, get stageVisible() { return stageVisible; } };

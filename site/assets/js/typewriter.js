// The hero's other machine: a 1940s portable typewriter, drawn in the same
// line art as the keyboard and shown in its place while the Typewriter switch
// is picked. Round keys on stems stand in four stepped rows; the carriage on
// top carries a platen, a sheet of paper and a return lever, and moves one
// character to the left for every character typed, like the real thing.
//
// A machine for Keyboard3D (see KeyboardModel in keyboard.js): layout() when
// the camera moves, drawKey() when a key moves, tick() and draw() for the
// carriage, type() for what gets printed.
//
// World axes as everywhere: x to the right, y toward the front, z up, in u
// (1u = 19.05 mm).

import { block, roundRect, circle, projectRing, pathOf, lineOf, hull, bounds } from "./iso.js";
import { el, setOnce, matrixOf, CAP, clamp } from "./svg.js";

// ---------- Geometry ----------

const DZ = 0.45;                 // the deck the keys stand on
const HT = 2.2;                  // the top of the body, where the carriage rides
const BX0 = -1.6, BX1 = 14.6, BY0 = -4.45, BY1 = 4.5; // the base plinth
const MID = 6.5;                 // the body's centre line, and the print point
const KR = 0.34, CAP_T = 0.14, RIM = 0.065, STEM_R = 0.05, TRAVEL = 0.2;
const ROW_Y = [0, 0.95, 1.9, 2.85];      // back row to front
const ROW_Z = [1.7, 1.45, 1.2, 0.95];    // cap bottoms: the rows step up toward the back
const SPACE = { cx: MID, cy: 3.75, len: 6.6, d: 0.42, z: 0.72 };
const CHEEK = [DZ + 0.12, 1.4];          // side frames: height at the front, and at the hood

// The carriage, at rest in the middle; it slides along x by `off`.
const RT = HT + 0.2;                     // rail top
const RAIL = { x0: -0.5, x1: 13.5, y0: -4.05, y1: -2.6 };
const PY = -3.3, PR = 0.5, PZ = RT + 0.55; // platen axis and radius
const PX0 = -0.05, PX1 = 13.05;
const KNOB_R = 0.56, KNOB_W = 0.55;
const LEVER = [[-0.32, -2.6, 3.2], [-1.05, -1.25, 3.72], [-1.5, -0.55, 3.86]];
const TILT = 10 * Math.PI / 180;         // the paper leans back a little
const PAPER = { x0: MID - 2.8, x1: MID + 2.8, h: 2.8 };
const CW = 0.2, COLS = 20, MARGIN = 0.8; // character pitch, line length, left margin
const LH = 0.34, V0 = 0.3, LINES = 5;    // line pitch, first line above the platen, lines kept
// Lines fade out as they rise toward here, well short of the paper's top edge.
const FADE_TOP = V0 + LINES * LH + 0.16;
const TEXT_X = PAPER.x0 + MARGIN;
const INK = CW / 0.6;                    // a mono font's advance is 0.6 em
const offAt = (col) => MID - (TEXT_X + (col + 0.5) * CW); // carriage offset that brings a column to the print point
const OFF = [offAt(COLS - 1), offAt(0)];  // how far it travels, left and right

// Round keys, as [code, legend, slot width, legend style]: "c" a letter,
// "w" a small word, "g" a glyph. Every code is one layout.js knows, so the
// sound, the readout and physical typing work as on the keyboard.
const L = (s) => [...s].map((ch) => ["Key" + ch, ch]);
const ROWS = [
  { x: 0, keys: [..."1234567890"].map((d) => ["Digit" + d, d]).concat([["Minus", "-"], ["Equal", "="], ["Backspace", "⌫", 1, "g"]]) },
  { x: 0.5, keys: L("QWERTYUIOP").concat([["BracketLeft", "["], ["BracketRight", "]"]]) },
  { x: 0.75, keys: L("ASDFGHJKL").concat([["Semicolon", ";"], ["Quote", "'"], ["Enter", "return", 1.8, "w"]]) },
  { x: -0.55, keys: [["ShiftLeft", "shift", 1.8, "w"]].concat(L("ZXCVBNM"), [["Comma", ","], ["Period", "."], ["Slash", "/"], ["ShiftRight", "shift", 1.8, "w"]]) },
];

const KEYS = [];
ROWS.forEach((row, ri) => {
  let x = row.x;
  for (const [code, legend, slot = 1, style = "c"] of row.keys) {
    const len = slot === 1 ? KR * 2 : slot - 0.32;
    KEYS.push({ code, legend, style, cx: x + slot / 2, cy: ROW_Y[ri], len, d: KR * 2, z: ROW_Z[ri], row: ri });
    x += slot;
  }
});
KEYS.push({ code: "Space", legend: "", style: "c", cx: SPACE.cx, cy: SPACE.cy, len: SPACE.len, d: SPACE.d, z: SPACE.z, row: 4, space: true });
for (const k of KEYS) { k.x = k.cx - k.len / 2; k.y = k.cy - k.d / 2; k.w = k.len; }

export const TYPEWRITER_KEYS = KEYS.length;

// What a key prints, plain and shifted.
const PLAIN = { Minus: "-", Equal: "=", BracketLeft: "[", BracketRight: "]", Semicolon: ";", Quote: "'", Comma: ",", Period: ".", Slash: "/", Backquote: "`", Backslash: "\\" };
const SHIFTED = { Digit1: "!", Digit2: "@", Digit3: "#", Digit4: "$", Digit5: "%", Digit6: "^", Digit7: "&", Digit8: "*", Digit9: "(", Digit0: ")", Minus: "_", Equal: "+", BracketLeft: "{", BracketRight: "}", Semicolon: ":", Quote: "\"", Comma: "<", Period: ">", Slash: "?", Backquote: "~", Backslash: "|" };
function charFor(code, shift) {
  if (code.startsWith("Key") && code.length === 4) return shift ? code[3] : code[3].toLowerCase();
  if (shift && SHIFTED[code]) return SHIFTED[code];
  if (code.startsWith("Digit")) return code[5];
  return PLAIN[code] || "";
}

// ---------- Solids ----------

const sub = (a, b) => [a[0] - b[0], a[1] - b[1], a[2] - b[2]];
const cross = (a, b) => [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]];
const norm = (a) => { const l = Math.hypot(a[0], a[1], a[2]) || 1; return [a[0] / l, a[1] / l, a[2] / l]; };
/** Toward the viewer. */
const viewDir = (cam) => [cam.st * cam.cp, cam.ct * cam.cp, cam.sp];
const facing = (cam, n) => { const v = viewDir(cam); return n[0] * v[0] + n[1] * v[1] + n[2] * v[2]; };

/** A screen vector for a world direction. */
function vec(cam, x, y, z) {
  const s = cam.scale;
  return [(x * cam.ct - y * cam.st) * s, ((x * cam.st + y * cam.ct) * cam.sp - z * cam.cp) * s];
}

/** An SVG matrix for a plane through o with axes u (text right) and d (text down). */
function planeAt(cam, o, u, d) {
  const [ox, oy] = cam.project(o[0], o[1], o[2]), [ux, uy] = vec(cam, ...u), [dx, dy] = vec(cam, ...d);
  return [ux, uy, dx, dy, ox, oy];
}

/**
 * A solid made by pushing a convex side profile [[y, z]...] along x from x0
 * to x1. Returns its visible faces as screen paths, each marked top if it
 * faces mostly up: together they tile the silhouette.
 */
function prism(cam, prof, x0, x1) {
  const n = prof.length;
  let area = 0;
  for (let i = 0; i < n; i++) { const [y1, z1] = prof[i], [y2, z2] = prof[(i + 1) % n]; area += y1 * z2 - y2 * z1; }
  const s = Math.sign(area) || 1;
  const A = prof.map(([y, z]) => cam.project(x0, y, z)), B = prof.map(([y, z]) => cam.project(x1, y, z));
  const faces = [];
  for (let i = 0; i < n; i++) {
    const j = (i + 1) % n, [y1, z1] = prof[i], [y2, z2] = prof[j];
    const nrm = norm([0, (z2 - z1) * s, -(y2 - y1) * s]);
    if (facing(cam, nrm) > 1e-6) faces.push({ d: pathOf([A[i], A[j], B[j], B[i]]), top: nrm[2] > 0.55 });
  }
  if (cam.st < -1e-6) faces.push({ d: pathOf(A), top: false });
  if (cam.st > 1e-6) faces.push({ d: pathOf(B), top: false });
  return faces;
}

/** A ring of radius r round point c, square to the unit axis u. */
function ring(cam, c, u, r, steps = 24) {
  const e1 = norm(Math.abs(u[2]) < 0.9 ? cross(u, [0, 0, 1]) : cross(u, [1, 0, 0])), e2 = cross(u, e1);
  const out = [];
  for (let i = 0; i < steps; i++) {
    const a = i / steps * Math.PI * 2, cs = Math.cos(a) * r, sn = Math.sin(a) * r;
    out.push(cam.project(c[0] + e1[0] * cs + e2[0] * sn, c[1] + e1[1] * cs + e2[1] * sn, c[2] + e1[2] * cs + e2[2] * sn));
  }
  return out;
}

/**
 * A cylinder from a to b: its silhouette, and the end facing the viewer
 * (with its centre and axis, for rings drawn on it).
 */
function tube(cam, a, b, r, steps = 24) {
  const u = norm(sub(b, a));
  const ra = ring(cam, a, u, r, steps), rb = ring(cam, b, u, r, steps);
  const toB = facing(cam, u) >= 0;
  return { body: pathOf(hull(ra.concat(rb))), cap: pathOf(toB ? rb : ra), end: toB ? b : a, u: toB ? u : [-u[0], -u[1], -u[2]] };
}

/** A flat, upright cylinder or stadium standing on z0 (key caps, spools, stems). */
function puck(cam, plan, z0, h) {
  const pb = projectRing(cam, plan, z0), pt = projectRing(cam, plan, z0 + h);
  return { body: pathOf(hull(pb.concat(pt))), top: pathOf(pt) };
}

const keyPlan = (cx, cy, len, d, inset = 0, steps = 7) =>
  roundRect(cx - len / 2 + inset, cy - d / 2 + inset, cx + len / 2 - inset, cy + d / 2 - inset, d / 2 - inset, steps);

// ---------- The machine ----------

export class TypewriterModel {
  constructor(host) {
    this.host = host;
    this.name = "typewriter";
    this.keys = KEYS.map((k) => ({ ...k, p: 0, v: 0, target: 0, held: false, lit: 0 }));
    this.byCode = new Map(this.keys.map((k) => [k.code, k]));
    // The page, as typed: one array of characters per line, the last one current.
    this.lines = [[]];
    this.col = 0;
    this.off = offAt(0);
    this.slide = null; // the carriage on its way: {from, to, t0, dur}
    this.feed = 1;     // 0..1 while the paper moves up a line
    this.feedAt = 0;
    this.kick = 0;     // the return lever, thrown
    this.textDirty = true;
    this.build();
    this.box = this.corners();
    // What the fit keeps clear of the page's words and controls: the machine,
    // and its dimension line and label on the ground in front.
    const dy = BY1 + 0.9;
    this.reach = this.box.concat([[BX0, dy - 0.3, 0], [BX1, dy - 0.3, 0], [BX0, dy + 0.75, 0], [BX1, dy + 0.75, 0]]);
  }

  /**
   * Points the drawing can reach, for framing it: the corners of every part
   * but the keys (the body holds those), carriage at both ends of its travel.
   */
  corners() {
    const pts = [];
    for (const p of this.parts) {
      if (p.key) continue;
      const [x0, x1, y0, y1, z0, z1] = p.box;
      for (const dx of p.moves ? OFF : [0]) {
        for (const x of [x0 + dx, x1 + dx]) for (const y of [y0, y1]) for (const z of [z0, z1]) pts.push([x, y, z]);
      }
    }
    for (const x of [BX0, BX1]) for (const y of [BY0, BY1]) pts.push([x, y, 0], [x, y, DZ]);
    return pts;
  }

  build() {
    const host = this.host;
    const gg = this.gGround = el("g", { class: "m-typewriter" }, host.groundSlot);
    this.gGuides = el("path", { class: "guide" }, gg);
    this.gShadow = el("path", { class: "shadow", fill: "url(#kb-hatch)" }, gg);
    this.gDim = el("g", { class: "dim" }, gg);
    this.gDimLine = el("path", {}, this.gDim);
    this.gDimText = el("text", { "text-anchor": "middle" }, this.gDim);
    const width = BX1 - BX0;
    this.gDimText.textContent = `${+width.toFixed(1)}u  ·  ${Math.round(width * 19.05)} mm`;

    const gm = this.gModel = el("g", { class: "m-typewriter tw" }, host.model);
    // The plinth is under everything; the rest is painted back to front.
    const base = el("g", { class: "case" }, gm);
    this.bBody = el("path", { class: "body" }, base);
    this.bTop = el("path", { class: "top" }, base);
    this.bRidge = el("path", { class: "ridge" }, base);
    this.bSpec = el("text", { class: "spec" }, base);
    this.bSpec.textContent = `Portable · ${KEYS.length} keys · 1940`;
    this.gParts = el("g", { class: "parts" }, gm);

    // Parts: {g, box: [x0, x1, y0, y1, z0, z1] (carriage at rest), moves}
    this.parts = [];
    const part = (cls, box, moves = false) => {
      const g = el("g", { class: cls }, this.gParts);
      this.parts.push({ g, box, moves });
      return g;
    };
    const faces = (g, n) => Array.from({ length: n }, () => el("path", {}, g));

    // Body: the hood at the back, and two cheeks either side of the keys.
    this.hood = part("case hood", [BX0 + 0.15, BX1 - 0.15, -4.3, -0.45, DZ, HT]);
    this.hoodFaces = faces(this.hood, 8);
    this.fan = el("path", { class: "fan" }, this.hood);
    this.fanBars = el("path", { class: "fan-bars" }, this.hood);
    this.badge = el("text", { class: "badge", "text-anchor": "middle" }, this.hood);
    this.badge.textContent = "clacktile";
    this.cheeks = [[BX0 + 0.15, -0.65], [13.65, BX1 - 0.15]].map(([a, b]) => {
      const g = part("case cheek", [a, b, -0.45, 4.2, DZ, CHEEK[1]]);
      return { g, x0: a, x1: b, faces: faces(g, 6) };
    });

    // Ribbon spools, and the ribbon itself (lit like the keyboard's LED).
    this.spools = [2.0, 11.0].map((x) => {
      const g = part("case spool", [x - 0.6, x + 0.6, -2.35, -1.15, HT, RT]);
      return { x, body: el("path", { class: "body" }, g), top: el("path", { class: "top" }, g), rings: el("path", { class: "spool-rings" }, g) };
    });
    const rib = part("ribbon-part", [2.45, 10.55, -2.58, -1.75, RT, RT + 0.01]);
    this.ribbon = el("path", { class: "ribbon" }, rib);

    // Carriage: rail, end plates, platen, knobs, lever, paper.
    const rail = part("case rail", [RAIL.x0, RAIL.x1, RAIL.y0, RAIL.y1, HT, RT], true);
    this.rail = { body: el("path", { class: "body" }, rail), top: el("path", { class: "top" }, rail), ridge: el("path", { class: "ridge" }, rail) };
    this.plates = [[RAIL.x0, PX0], [PX1, RAIL.x1]].map(([a, b]) => {
      const g = part("case plate", [a, b, -3.95, -2.7, RT, PZ + 0.15], true);
      return { x0: a, x1: b, body: el("path", { class: "body" }, g), top: el("path", { class: "top" }, g), ridge: el("path", { class: "ridge" }, g) };
    });
    const platen = part("case platen", [PX0, PX1, PY - PR, PY + PR, PZ - PR, PZ + PR], true);
    this.platen = { body: el("path", { class: "body" }, platen), cap: el("path", { class: "top" }, platen) };
    this.knobs = [[RAIL.x0 - KNOB_W, RAIL.x0], [RAIL.x1, RAIL.x1 + KNOB_W]].map(([a, b]) => {
      const g = part("case knob", [a, b, PY - KNOB_R, PY + KNOB_R, PZ - KNOB_R, PZ + KNOB_R], true);
      return { x0: a, x1: b, body: el("path", { class: "body" }, g), cap: el("path", { class: "top" }, g), rings: el("path", { class: "knob-ring" }, g) };
    });
    const lv = part("case lever", leverBox(), true);
    this.lever = { rod: el("path", { class: "body" }, lv), grip: el("path", { class: "body" }, lv), cap: el("path", { class: "top" }, lv) };
    const paper = part("paper-part", [PAPER.x0, PAPER.x1, PY - PAPER.h * Math.sin(TILT), PY, PZ + PR, PZ + PR + PAPER.h * Math.cos(TILT)], true);
    this.paper = el("path", { class: "paper" }, paper);
    this.ink = el("g", { class: "ink" }, paper);
    this.inkLines = Array.from({ length: LINES + 1 }, () => el("text", { "font-size": (INK * 0.92).toFixed(3) }, this.ink));

    // Keys: stem, cap, rim, legend.
    for (const k of this.keys) {
      const g = el("g", { class: "key", "data-code": k.code });
      k.el = g;
      k.stem = el("path", { class: "stem" }, g);
      k.body = el("path", { class: "body" }, g);
      k.top = el("path", { class: "top" }, g);
      k.dish = el("path", { class: "dish" }, g);
      k.texts = [];
      if (k.legend) {
        const t = el("text", { class: "lg " + k.style }, g);
        t.textContent = k.legend;
        k.texts.push(t);
      }
      this.gParts.appendChild(g);
      this.parts.push({ g, box: [k.x, k.x + k.w, k.y, k.y + k.d, DZ, k.z + CAP_T + 0.08], key: k });
    }
  }

  setColor(c) { this.ribbon.style.setProperty("--led", c); }
  setLed(v) { this.ribbon.style.opacity = (0.4 + v * 0.6).toFixed(3); }

  // ---------- Typing ----------

  /** Prints what a key types. True if it did anything. */
  type(code, k) {
    if (code === "Enter") { this.newline(); return true; }
    if (code === "Backspace") { if (this.col > 0) this.moveTo(this.col - 1, 80); return true; }
    if (code === "Space") { this.advance(); return true; }
    const shift = this.byCode.get("ShiftLeft").held || this.byCode.get("ShiftRight").held;
    const ch = charFor(code, shift);
    if (!ch) return !!k;
    // A real typewriter strikes over what is there; the new letter wins.
    const line = this.lines[this.lines.length - 1];
    while (line.length < this.col) line.push(" ");
    line[this.col] = ch;
    this.textDirty = true;
    this.advance();
    return true;
  }

  advance() {
    if (this.col + 1 >= COLS) this.newline();
    else this.moveTo(this.col + 1, 70);
  }

  newline() {
    this.lines.push([]);
    if (this.lines.length > LINES + 1) this.lines.shift();
    this.moveTo(0, 460);
    this.textDirty = true;
    if (this.host.reduced) return;
    this.feed = 0;
    this.feedAt = this.kickAt = performance.now();
  }

  moveTo(col, dur) {
    this.col = col;
    const to = offAt(col);
    if (this.host.reduced) { this.off = to; this.slide = null; this.feed = 1; this.carDirty = true; return; }
    this.slide = { from: this.off, to, t0: performance.now(), dur };
    this.host.invalidate();
  }

  /** Moves the carriage, the paper and the lever on. True while anything moves. */
  tick(now) {
    let busy = false;
    const s = this.slide;
    if (s) {
      const a = Math.min(1, Math.max(0, now - s.t0) / s.dur);
      // A step lands with a snap; a return glides out and settles.
      const e = s.dur > 200 ? (a < 0.5 ? 4 * a * a * a : 1 - Math.pow(-2 * a + 2, 3) / 2) : 1 - Math.pow(1 - a, 3);
      this.off = s.from + (s.to - s.from) * e;
      if (a >= 1) this.slide = null;
      this.carDirty = true;
      busy = true;
    }
    if (this.feed < 1) {
      const a = Math.min(1, Math.max(0, now - this.feedAt) / 320);
      this.feed = 1 - Math.pow(1 - a, 3);
      this.textDirty = true;
      busy = true;
    }
    if (this.kickAt) {
      const a = (now - this.kickAt) / 460;
      this.kick = a >= 1 ? 0 : Math.sin(Math.min(1, a * 1.6) * Math.PI) * (1 - a * 0.4);
      if (a >= 1) this.kickAt = 0;
      this.carDirty = true;
      busy = true;
    }
    return busy;
  }

  // ---------- Drawing ----------

  // Everything that changes only with the camera.
  layout(cam) {
    this.cam = cam;
    const flip = cam.ct < 0;
    this.flip = flip;

    // Ground: construction lines, hatched shadow, dimension.
    const L = 40;
    this.gGuides.setAttribute("d",
      lineOf(cam.project(BX0 - L, BY1 + 0.9, 0), cam.project(BX1 + L, BY1 + 0.9, 0)) +
      lineOf(cam.project(BX0 - 1.1, BY0 - L, 0), cam.project(BX0 - 1.1, BY1 + L, 0)) +
      lineOf(cam.project(BX0 - L, BY0 - 1.4, 0), cam.project(BX1 + L, BY0 - 1.4, 0)));
    const foot = roundRect(BX0, BY0, BX1, BY1, 0.45);
    const shadowPts = projectRing(cam, foot, 0).concat(projectRing(cam, foot.map(([x, y]) => [x + 0.9, y + 1.4]), 0));
    this.gShadow.setAttribute("d", pathOf(hull(shadowPts)));
    const dy = BY1 + 0.9;
    const tick = (x) => lineOf(cam.project(x, dy - 0.28, 0), cam.project(x, dy + 0.28, 0));
    this.gDimLine.setAttribute("d", lineOf(cam.project(BX0, dy, 0), cam.project(BX1, dy, 0)) + tick(BX0) + tick(BX1));
    this.gDimText.setAttribute("transform", matrixOf(cam.planeMatrix((BX0 + BX1) / 2, dy + 0.55 - (flip ? 0.34 * CAP : 0), 0), flip));
    setOnce(this.gDimText, "font-size", "0.34");

    // Plinth, and its label on the front strip.
    const b = block(cam, { x0: BX0, y0: BY0, x1: BX1, y1: BY1, z0: 0, h: DZ, r: 0.45 });
    this.bBody.setAttribute("d", b.body);
    this.bTop.setAttribute("d", b.top);
    this.bRidge.setAttribute("d", b.ridge);
    const sy = 4.42, ssz = 0.2;
    this.bSpec.setAttribute("transform", matrixOf(cam.planeMatrix(BX1 - 0.55, flip ? sy - ssz * CAP : sy, DZ), flip));
    setOnce(this.bSpec, "font-size", ssz);
    setOnce(this.bSpec, "text-anchor", flip ? "start" : "end");

    // Hood: low at the front over the keys, flat on top for the carriage.
    const hood = [[-4.3, DZ], [-0.45, DZ], [-0.45, 1.4], [-1.0, HT], [-4.0, HT], [-4.3, HT - 0.3]];
    this.fill(this.hoodFaces, prism(cam, hood, BX0 + 0.15, BX1 - 0.15));
    // The typebar basket, seen through its opening in the top.
    const fc = [MID, -2.6], arc = (r, a0 = 0, a1 = Math.PI, n = 24) =>
      Array.from({ length: n + 1 }, (_, i) => { const a = a0 + (a1 - a0) * i / n; return cam.project(fc[0] + Math.cos(a) * r, fc[1] + Math.sin(a) * r * 0.95, HT); });
    this.fan.setAttribute("d", pathOf(arc(1.42)));
    let bars = pathOf(arc(0.36), false);
    for (let i = 1; i < 22; i++) {
      const a = Math.PI * i / 22;
      bars += lineOf(cam.project(fc[0] + Math.cos(a) * 0.42, fc[1] + Math.sin(a) * 0.4, HT), cam.project(fc[0] + Math.cos(a) * 1.3, fc[1] + Math.sin(a) * 1.24, HT));
    }
    this.fanBars.setAttribute("d", bars);
    // The badge on the sloped front panel: hidden when the panel faces away,
    // turned round in place when read from behind.
    const dn = norm([0, 0.55, -0.8]), pn = [0, -dn[2], dn[1]];
    const bsz = 0.34, vb = 0.485 + bsz * CAP / 2, v = flip ? vb - bsz * CAP : vb;
    this.badge.style.display = facing(cam, pn) > 0.05 ? "" : "none";
    this.badge.setAttribute("transform", matrixOf(planeAt(cam, [MID, -1.0 + dn[1] * v, HT + dn[2] * v], [1, 0, 0], dn), flip));
    setOnce(this.badge, "font-size", bsz);

    // Cheeks either side of the keys, falling low toward the front.
    const cheek = [[-0.45, DZ], [4.2, DZ], [4.2, CHEEK[0]], [-0.45, CHEEK[1]]];
    for (const c of this.cheeks) this.fill(c.faces, prism(cam, cheek, c.x0, c.x1));

    // Spools and ribbon.
    for (const s of this.spools) {
      const p = puck(cam, circle(s.x, -1.75, 0.6, 32), HT, 0.2);
      s.body.setAttribute("d", p.body);
      s.top.setAttribute("d", p.top);
      s.rings.setAttribute("d", pathOf(projectRing(cam, circle(s.x, -1.75, 0.44, 28), RT)) + pathOf(projectRing(cam, circle(s.x, -1.75, 0.13, 14), RT)));
    }
    const rz = RT + 0.005;
    this.ribbon.setAttribute("d", pathOf([cam.project(2.42, -1.95, rz), cam.project(MID - 0.3, -2.5, rz), cam.project(MID + 0.3, -2.5, rz), cam.project(10.58, -1.95, rz)], false) +
      pathOf(projectRing(cam, roundRect(MID - 0.3, -2.58, MID + 0.3, -2.42, 0.04), rz)));

    this.sortParts();
  }

  /** Fills a pool of paths with a prism's faces. */
  fill(pool, faces) {
    pool.forEach((p, i) => {
      const f = faces[i];
      if (!f) { if (p._d) { p.setAttribute("d", ""); p._d = ""; } return; }
      if (p._d !== f.d) { p.setAttribute("d", f.d); p._d = f.d; }
      setOnce(p, "class", f.top ? "top" : "body");
    });
  }

  /** The carriage and the paper, wherever it has slid to. */
  draw(fresh) {
    if (fresh || this.carDirty) { this.drawCarriage(); this.carDirty = false; this.textDirty = true; }
    if (this.textDirty) { this.drawText(); this.textDirty = false; }
  }

  drawCarriage() {
    const cam = this.cam, o = this.off;
    const r = block(cam, { x0: RAIL.x0 + o, y0: RAIL.y0, x1: RAIL.x1 + o, y1: RAIL.y1, z0: HT, h: RT - HT, r: 0.12 });
    this.rail.body.setAttribute("d", r.body); this.rail.top.setAttribute("d", r.top); this.rail.ridge.setAttribute("d", r.ridge);
    for (const p of this.plates) {
      const s = block(cam, { x0: p.x0 + o, y0: -3.95, x1: p.x1 + o, y1: -2.7, z0: RT, h: PZ + 0.15 - RT, r: 0.08 });
      p.body.setAttribute("d", s.body); p.top.setAttribute("d", s.top); p.ridge.setAttribute("d", s.ridge);
    }
    const pl = tube(cam, [PX0 + o, PY, PZ], [PX1 + o, PY, PZ], PR, 32);
    this.platen.body.setAttribute("d", pl.body);
    this.platen.cap.setAttribute("d", pl.cap);
    for (const k of this.knobs) {
      const t = tube(cam, [k.x0 + o, PY, PZ], [k.x1 + o, PY, PZ], KNOB_R, 32);
      k.body.setAttribute("d", t.body);
      k.cap.setAttribute("d", t.cap);
      k.rings.setAttribute("d", pathOf(ring(cam, t.end, t.u, KNOB_R * 0.62, 24)) + pathOf(ring(cam, t.end, t.u, KNOB_R * 0.16, 12)));
    }
    // The lever swings back toward the platen while the carriage returns.
    const [a, b, c] = LEVER.map(([x, y, z], i) => [x + o + (i ? this.kick * 0.35 * i : 0), y - (i ? this.kick * 0.25 * i : 0), z]);
    this.lever.rod.setAttribute("d", tube(cam, a, b, 0.06, 12).body);
    const g = tube(cam, b, c, 0.12, 16);
    this.lever.grip.setAttribute("d", g.body);
    this.lever.cap.setAttribute("d", g.cap);
    // Paper, rising from the top of the platen.
    const up = [0, -Math.sin(TILT) * PAPER.h, Math.cos(TILT) * PAPER.h], z0 = PZ + PR;
    this.paper.setAttribute("d", pathOf([
      cam.project(PAPER.x0 + o, PY, z0), cam.project(PAPER.x1 + o, PY, z0),
      cam.project(PAPER.x1 + o, PY + up[1], z0 + up[2]), cam.project(PAPER.x0 + o, PY + up[1], z0 + up[2]),
    ]));
  }

  // The typed lines on the paper. Seen from behind, the paper hides them;
  // seen from behind and above, each line turns round in place.
  drawText() {
    const cam = this.cam, o = this.off;
    const n = [0, Math.cos(TILT), Math.sin(TILT)];
    const front = facing(cam, n) > 0.04;
    this.ink.style.display = front ? "" : "none";
    if (!front) return;
    const flip = this.flip, size = INK * 0.92, down = [0, Math.sin(TILT), -Math.cos(TILT)];
    const xs = (len) => { let s = ""; for (let i = 0; i < len; i++) s += (i * CW + (CW - INK * 0.6 * 0.92) / 2).toFixed(3) + " "; return s; };
    for (let i = 0; i < this.inkLines.length; i++) {
      const t = this.inkLines[i], line = this.lines[this.lines.length - 1 - i];
      const v = V0 + (i - (1 - this.feed)) * LH;
      const alpha = line && line.length ? clamp((FADE_TOP - v) / (LH * 1.6), 0, 1) * clamp((v - V0 + LH * 0.98) / (LH * 0.5), 0, 1) : 0;
      if (!alpha) { if (t._vis !== 0) { t.style.display = "none"; t._vis = 0; } continue; }
      if (t._vis !== 1) { t.style.display = ""; t._vis = 1; }
      const str = line.join("").replace(/ /g, " ");
      if (t._str !== str) { t.textContent = str; t.setAttribute("x", xs(str.length)); t._str = str; }
      t.style.opacity = alpha >= 1 ? "" : alpha.toFixed(3);
      // Plane coordinates: u along the line from its left margin, v up the page.
      // Turned round, a line spins about its own typed span, so it stays on
      // the columns where it was struck.
      const vv = flip ? v - size * CAP : v, u0 = flip ? str.length * CW : 0;
      const org = [TEXT_X + o + u0, PY - Math.sin(TILT) * vv, PZ + PR + Math.cos(TILT) * vv];
      t.setAttribute("transform", matrixOf(planeAt(cam, org, [1, 0, 0], down), flip));
    }
  }

  drawKey(k) {
    const cam = this.cam;
    const z0 = k.z - Math.max(-0.3, k.p) * TRAVEL;
    // Stems: one under a round key, two under the space bar.
    const stems = k.space ? [k.cx - 2.6, k.cx + 2.6] : [k.cx];
    let sd = "";
    for (const sx of stems) sd += puck(cam, circle(sx, k.cy, STEM_R, 10), DZ, z0 - DZ).body;
    k.stem.setAttribute("d", sd);
    const plan = keyPlan(k.cx, k.cy, k.len, k.d);
    const cap = puck(cam, plan, z0, k.space ? 0.12 : CAP_T);
    k.body.setAttribute("d", cap.body);
    k.top.setAttribute("d", cap.top);
    const zt = z0 + (k.space ? 0.12 : CAP_T);
    k.dish.setAttribute("d", pathOf(projectRing(cam, keyPlan(k.cx, k.cy, k.len, k.d, RIM), zt)));
    if (!k.texts.length) return;
    // Seen from behind, the legend turns round the middle of the cap.
    const flip = this.flip, t = k.texts[0];
    const size = k.style === "w" ? 0.15 : k.style === "g" ? 0.24 : 0.3;
    let x = k.cx, y = k.cy + size * CAP / 2;
    if (flip) y = 2 * k.cy - y;
    t.setAttribute("transform", matrixOf(cam.planeMatrix(x, y, zt), flip));
    setOnce(t, "font-size", size);
    setOnce(t, "text-anchor", "middle");
  }

  // Paint order, back to front. Parts never overlap in space, so a plane
  // square to one axis separates any two; the one on the camera's side is
  // nearer and paints later. Up comes first (the camera is always above),
  // then front to back, then side to side: the carriage only slides along x,
  // so its order against the rest never changes while it moves.
  sortParts() {
    const cam = this.cam, parts = this.parts, n = parts.length;
    const scr = parts.map((p) => {
      const [x0, x1, y0, y1, z0, z1] = p.box, a = p.moves ? x0 + OFF[0] : x0, b = p.moves ? x1 + OFF[1] : x1;
      return bounds(cam, [[a, y0, z0], [b, y0, z0], [a, y1, z0], [b, y1, z0], [a, y0, z1], [b, y0, z1], [a, y1, z1], [b, y1, z1]]);
    });
    const E = 1e-6;
    const nearer = (A, B) => { // is A in front of B?
      const a = A.box, b = B.box;
      if (a[5] <= b[4] + E) return false;
      if (b[5] <= a[4] + E) return true;
      if (a[3] <= b[2] + E) return cam.ct < 0;
      if (b[3] <= a[2] + E) return cam.ct > 0;
      if (a[1] <= b[0] + E) return cam.st < 0;
      if (b[1] <= a[0] + E) return cam.st > 0;
      return depthOf(cam, a) > depthOf(cam, b);
    };
    const after = parts.map(() => []), indeg = new Array(n).fill(0);
    for (let i = 0; i < n; i++) {
      for (let j = i + 1; j < n; j++) {
        const a = scr[i], b = scr[j];
        if (a.x1 <= b.x0 || b.x1 <= a.x0 || a.y1 <= b.y0 || b.y1 <= a.y0) continue;
        if (nearer(parts[i], parts[j])) { after[j].push(i); indeg[i]++; } else { after[i].push(j); indeg[j]++; }
      }
    }
    const depth = parts.map((p) => depthOf(cam, p.box));
    const done = new Array(n).fill(false), order = [];
    for (let c = 0; c < n; c++) {
      let pick = -1;
      for (let i = 0; i < n; i++) if (!done[i] && indeg[i] === 0 && (pick < 0 || depth[i] < depth[pick])) pick = i;
      if (pick < 0) for (let i = 0; i < n; i++) if (!done[i] && (pick < 0 || depth[i] < depth[pick])) pick = i;
      done[pick] = true;
      order.push(pick);
      for (const j of after[pick]) indeg[j]--;
    }
    const sig = order.join(",");
    if (sig === this._order) return;
    this._order = sig;
    let ref = this.gParts.firstChild;
    for (const i of order) {
      const g = parts[i].g;
      if (g === ref) ref = ref.nextSibling;
      else this.gParts.insertBefore(g, ref);
    }
  }
}

function depthOf(cam, b) {
  return cam.depth((b[0] + b[1]) / 2, (b[2] + b[3]) / 2, (b[4] + b[5]) / 2);
}

function leverBox() {
  const [a, b, c] = LEVER, r = 0.12;
  const xs = [a[0], b[0], c[0]], ys = [a[1], b[1], c[1]], zs = [a[2], b[2], c[2]];
  // The lever swings back a little on a return: leave it room.
  return [Math.min(...xs) - r, Math.max(...xs) + 0.75, Math.min(...ys) - 0.06, Math.max(...ys) + r, Math.min(...zs) - r, Math.max(...zs) + r];
}

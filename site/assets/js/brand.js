// Brand page figures, all drawn live from the same projection as the site.

import { Camera, block, roundRect, projectRing, pathOf, lineOf, bounds, hull } from "./iso.js";
import * as audio from "./audio.js";
import { reveal, finish } from "./reveal.js";

const $ = (s, r = document) => r.querySelector(s);
const $$ = (s, r = document) => Array.from(r.querySelectorAll(s));
const NS = "http://www.w3.org/2000/svg";
const el = (tag, attrs = {}, parent) => {
  const n = document.createElementNS(NS, tag);
  for (const k in attrs) n.setAttribute(k, attrs[k]);
  if (parent) parent.appendChild(n);
  return n;
};
const reduced = matchMedia("(prefers-reduced-motion: reduce)").matches;
const fig = (name) => $(`[data-fig="${name}"]`);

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

// The key spring the site uses: stiff and critically damped going down, a
// softer underdamped spring coming back up. Sub-stepped so it stays stable.
function spring(state, target, dt) {
  const down = target > 0.5, k = down ? 9000 : 900, c = 2 * Math.sqrt(k) * (down ? 1 : 0.42);
  const n = Math.max(1, Math.ceil(dt / 0.004)), h = dt / n;
  for (let i = 0; i < n; i++) { state.v += (k * (target - state.p) - c * state.v) * h; state.p += state.v * h; }
}

// The mark's geometry (kept in step with site/tools/brand-assets.mjs).
const MARK = { x0: 0, y0: 0, x1: 1, y1: 1, h: 0.5, r: 0.13, rTop: 0.1, taper: 0.15, dish: 0.08 };
const markShape = (cam, press = 0) => block(cam, { ...MARK, z0: -press * 0.16 });

function fit(svg, cam, pts, pad = 10, extra = {}) {
  const b = bounds(cam, pts);
  const l = extra.l ?? pad, r = extra.r ?? pad, t = extra.t ?? pad, bo = extra.b ?? pad;
  svg.setAttribute("viewBox", `${(b.x0 - l).toFixed(1)} ${(b.y0 - t).toFixed(1)} ${(b.w + l + r).toFixed(1)} ${(b.h + t + bo).toFixed(1)}`);
  return b;
}
// A callout label in two short lines, "name · role" as name over role,
// centred on the end of its leader at y. Labels keep one size at every
// figure scale, so short lines are what keep them inside small figures.
function label(svg, x, y, text, anchor = "start") {
  const t = el("text", { class: "dimtext", x, y, "text-anchor": anchor }, svg);
  const [a, b] = text.split(" · ");
  el("tspan", { x, dy: b ? "-0.25em" : "0.35em" }, t).textContent = a;
  if (b) el("tspan", { x, dy: "1.2em" }, t).textContent = b;
  return t;
}
const cube = (x0, y0, x1, y1, z0, z1) => [[x0, y0, z0], [x1, y0, z0], [x0, y1, z0], [x1, y1, z0], [x0, y0, z1], [x1, y0, z1], [x0, y1, z1], [x1, y1, z1]];

function drawMark(g, cam, press = 0) {
  const m = markShape(cam, press);
  const parts = g._parts || (g._parts = {
    body: el("path", { class: "m-body" }, g), top: el("path", { class: "m-top" }, g),
    ridge: el("path", { class: "m-line" }, g), dish: el("path", { class: "m-dish" }, g),
  });
  parts.body.setAttribute("d", m.body); parts.top.setAttribute("d", m.top);
  parts.ridge.setAttribute("d", m.ridge); parts.dish.setAttribute("d", m.dish);
}

// ---------- Hero: the mark over its construction ----------
{
  const svg = fig("construction");
  const cam = new Camera({ scale: 150 });
  fit(svg, cam, cube(-0.55, -0.55, 1.6, 1.55, 0, 0.5), 20, { r: 150, t: 40, b: 30 });
  // Grid
  let minor = "", major = "";
  for (let i = -4; i <= 5; i++) {
    const seg = lineOf(cam.project(i * 0.5, -2.5, 0), cam.project(i * 0.5, 3.5, 0));
    if (i % 2 === 0) major += seg; else minor += seg;
  }
  for (let j = -5; j <= 7; j++) {
    const seg = lineOf(cam.project(-2.5, j * 0.5, 0), cam.project(3.5, j * 0.5, 0));
    if (j % 2 === 0) major += seg; else minor += seg;
  }
  const defs = el("defs", {}, svg);
  const rg = el("radialGradient", { id: "c-fade", cx: "50%", cy: "55%", r: "50%" }, defs);
  el("stop", { offset: "0.35", "stop-color": "#fff" }, rg);
  el("stop", { offset: "1", "stop-color": "#fff", "stop-opacity": "0" }, rg);
  const mask = el("mask", { id: "c-mask", maskContentUnits: "objectBoundingBox" }, defs);
  el("rect", { width: 1, height: 1, fill: "url(#c-fade)" }, mask);
  const gGrid = el("g", { mask: "url(#c-mask)" }, svg);
  el("path", { class: "grid", d: minor }, gGrid);
  el("path", { class: "grid major", d: major }, gGrid);
  // Construction: footprint, the taper inset, extended edges.
  const ext = 0.9;
  el("path", { class: "guide", d:
    lineOf(cam.project(-ext, 1, 0), cam.project(1 + ext, 1, 0)) +
    lineOf(cam.project(0, -ext, 0), cam.project(0, 1 + ext, 0)) +
    lineOf(cam.project(1, -ext, 0), cam.project(1, 1 + ext, 0)) +
    lineOf(cam.project(-ext, 0, 0), cam.project(1 + ext, 0, 0)) }, svg);
  el("path", { class: "guide", d: pathOf(projectRing(cam, roundRect(0.15, 0.15, 0.85, 0.85, 0.1), 0)) }, svg);
  // Verticals from the top corners down to the ground.
  el("path", { class: "guide", d: [[0.15, 0.15], [0.85, 0.15], [0.15, 0.85], [0.85, 0.85]].map(([x, y]) => lineOf(cam.project(x, y, 0), cam.project(x, y, 0.5))).join("") }, svg);
  // The mark.
  const g = el("g", { class: "mk" }, svg);
  drawMark(g, cam);
  // Dimensions.
  const dim = (a, b, off, label, side = 1) => {
    const [ax, ay] = cam.project(...a), [bx, by] = cam.project(...b);
    const [ox, oy] = off;
    const A = [ax + ox, ay + oy], B = [bx + ox, by + oy];
    const tick = (p) => `M${(p[0] - oy * 0.18).toFixed(1)} ${(p[1] + ox * 0.18).toFixed(1)}L${(p[0] + oy * 0.18).toFixed(1)} ${(p[1] - ox * 0.18).toFixed(1)}`;
    el("path", { class: "dimline", d: lineOf(A, B) + tick(A) + tick(B) + lineOf([ax, ay], A) + lineOf([bx, by], B) }, svg);
    const t = el("text", { class: "dimtext", x: ((A[0] + B[0]) / 2 + side * 8).toFixed(1), y: ((A[1] + B[1]) / 2 + 4).toFixed(1), "text-anchor": side > 0 ? "start" : "end" }, svg);
    t.textContent = label;
  };
  dim([0, 1, 0], [1, 1, 0], [10, 18], "1u · 19.05 mm");
  dim([0, 0, 0], [0, 1, 0], [-14, 22], "1u", -1);
  dim([0, 0, 0], [0, 0, 0.5], [-34, 0], "0.5u", -1);
  // Taper callout.
  const tp = cam.project(0.85, 0.15, 0.5);
  el("path", { class: "dimline", d: `M${tp[0].toFixed(1)} ${tp[1].toFixed(1)}l26 -34h40` }, svg);
  label(svg, (tp[0] + 70).toFixed(1), (tp[1] - 34).toFixed(1), "taper 0.15u · dish 0.08u");
  // 30° angle arc at the front corner.
  const c = cam.project(1, 1, 0);
  const r = 46, a0 = 0, a1 = -30 * Math.PI / 180;
  el("path", { class: "dimline", d: `M${c[0]} ${c[1]}h${r + 14}M${(c[0] + r).toFixed(1)} ${c[1].toFixed(1)}A${r} ${r} 0 0 0 ${(c[0] + r * Math.cos(a1)).toFixed(1)} ${(c[1] + r * Math.sin(a1)).toFixed(1)}` }, svg);
  const at = el("text", { class: "dimtext", x: (c[0] + r + 18).toFixed(1), y: (c[1] - 8).toFixed(1) }, svg);
  at.textContent = "30°";
}

// ---------- Mark tiles ----------
for (const [name, press] of [["mark", 0], ["mark-light", 0], ["mark-small", 0]]) {
  const svg = fig(name);
  const cam = new Camera({ scale: 20 });
  fit(svg, cam, cube(0, 0, 1, 1, -0.2, 0.5), 2.5);
  drawMark(el("g", {}, svg), cam, press);
}
{
  // The primary mark is a key: press it.
  const btn = $("[data-press]");
  const svg = fig("mark");
  const cam = new Camera({ scale: 20 });
  const g = svg.querySelector("g");
  let p = 0, v = 0, target = 0, raf = 0, last = 0;
  const step = (t) => {
    raf = 0;
    const dt = Math.min(0.04, (t - (last || t)) / 1000) || 1 / 60; last = t;
    const st = { p, v }; spring(st, target, dt); p = st.p; v = st.v;
    if (Math.abs(target - p) < 0.002 && Math.abs(v) < 0.01) { p = target; v = 0; last = 0; } else raf = requestAnimationFrame(step);
    drawMark(g, cam, p);
  };
  const go = (t) => { target = t; if (reduced) { p = t; drawMark(g, cam, p); return; } if (!raf) raf = requestAnimationFrame(step); };
  let held = false;
  btn.addEventListener("pointerdown", (e) => { e.preventDefault(); finish(svg); held = true; btn.classList.add("down"); go(1); audio.ensureContext(); audio.press("KeyK", "down"); });
  const up = () => { if (!held) return; held = false; btn.classList.remove("down"); go(0); audio.press("KeyK", "up"); };
  btn.addEventListener("pointerup", up);
  btn.addEventListener("pointerleave", up);
  btn.addEventListener("click", (e) => { if (e.detail === 0) { finish(svg); go(1); audio.ensureContext(); audio.press("KeyK", "down"); setTimeout(() => { go(0); audio.press("KeyK", "up"); }, 90); } });
  audio.select("creamy");
}

// ---------- Stroke roles ----------
{
  const host = $("[data-roles]");
  const roles = [
    ["lo", "#343434", "Receding", "Guides and inner details."],
    ["mid", "#575757", "Ordinary", "Most lines: ridges, walls, construction."],
    ["edge", "#8a8a8a", "Silhouette", "Outlines against the ground."],
    ["hi", "#f0f0f0", "Lit", "Only what is touched or active."],
    ["grid", "rgba(255,255,255,.085)", "Grid", "The isometric lattice. Every 4th line is stronger."],
  ];
  for (const [key, color, name, use] of roles) {
    const row = document.createElement("div");
    row.className = "role";
    row.innerHTML = `<svg viewBox="0 0 240 24" preserveAspectRatio="none" aria-hidden="true"><path d="M0 12 H240" style="stroke:${color}"${key === "mid" ? ' stroke-dasharray="5 6"' : ""}/></svg><b>${name}</b><code>${key}</code><span>${use}</span>`;
    host.appendChild(row);
  }
}

// ---------- Grid sample ----------
{
  const svg = fig("grid");
  const cam = new Camera({ scale: 26 });
  fit(svg, cam, cube(-3, -3, 7, 6, 0, 1), 4);
  let minor = "", major = "";
  for (let i = -3; i <= 7; i++) { const s = lineOf(cam.project(i, -3, 0), cam.project(i, 6, 0)); if (i % 4 === 0) major += s; else minor += s; }
  for (let j = -3; j <= 6; j++) { const s = lineOf(cam.project(-3, j, 0), cam.project(7, j, 0)); if (j % 4 === 0) major += s; else minor += s; }
  el("path", { class: "grid", d: minor }, svg);
  el("path", { class: "grid major", d: major }, svg);
  el("path", { class: "guide", d: lineOf(cam.project(-3, 3, 0), cam.project(7, 3, 0)) + lineOf(cam.project(1, -3, 0), cam.project(1, 6, 0)) }, svg);
  const b = block(cam, { x0: 1, y0: 1, x1: 4, y1: 3, z0: 0, h: 0.7, r: 0.2 });
  el("path", { class: "f-body", d: b.body }, svg);
  el("path", { class: "f-top", d: b.top }, svg);
  el("path", { class: "f-ridge", d: b.ridge }, svg);
}

// ---------- Anatomy ----------
{
  const svg = fig("anatomy");
  const cam = new Camera({ scale: 70 });
  fit(svg, cam, cube(-0.4, -0.4, 2.6, 2.2, 0, 0.8), 14, { l: 190, r: 190, t: 40 });
  const defs = el("defs", {}, svg);
  const pat = el("pattern", { id: "an-hatch", width: 4, height: 4, patternUnits: "userSpaceOnUse", patternTransform: "rotate(-30)" }, defs);
  el("line", { x1: 0, y1: 0, x2: 0, y2: 4, stroke: "rgba(0,0,0,.6)", "stroke-width": 1.2 }, pat);
  const foot = roundRect(0, 0, 2, 2, 0.2);
  el("path", { class: "f-shadow", d: pathOf(hull(projectRing(cam, foot, 0).concat(projectRing(cam, foot.map(([x, y]) => [x + 0.4, y + 0.6]), 0)))) }, svg);
  const b = block(cam, { x0: 0, y0: 0, x1: 2, y1: 2, z0: 0, h: 0.7, r: 0.22, rTop: 0.18, taper: 0.22, dish: 0.16 });
  el("path", { class: "f-body", d: b.body }, svg);
  el("path", { class: "f-top lit", d: b.top }, svg);
  el("path", { class: "f-ridge", d: b.ridge }, svg);
  el("path", { class: "f-dish", d: b.dish }, svg);
  const call = (p, dx, dy, text) => {
    const [x, y] = cam.project(...p);
    const q = [x + dx, y + dy];
    el("path", { class: "dimline", d: lineOf([x, y], q) + `M${q[0].toFixed(1)} ${q[1].toFixed(1)}h${dx < 0 ? -10 : 10}` }, svg);
    label(svg, (q[0] + (dx < 0 ? -14 : 14)).toFixed(1), q[1].toFixed(1), text, dx < 0 ? "end" : "start");
  };
  call([0, 1.0, 0.35], -44, -24, "silhouette · edge");
  call([1.75, 0.3, 0.7], 30, -24, "top face · lit");
  call([1.0, 1.0, 0.7], 150, -10, "dish · lo");
  const r = b.ridge.match(/M([\d.-]+) ([\d.-]+)L([\d.-]+) ([\d.-]+)/);
  if (r) {
    const mx = (+r[1] + +r[3]) / 2, my = (+r[2] + +r[4]) / 2;
    el("path", { class: "dimline", d: `M${mx} ${my}l-30 36h-10` }, svg);
    label(svg, (mx - 44).toFixed(1), (my + 36).toFixed(1), "ridge · mid", "end");
  }
  call([2.3, 2.5, 0], 26, 30, "shadow · hatch");
}

// ---------- Annotation ----------
{
  const svg = fig("annotation");
  svg.setAttribute("viewBox", "0 0 360 200");
  el("path", { class: "dimline", d: "M30 40H250M30 33V47M250 33V47" }, svg);
  const t1 = el("text", { class: "dimtext", x: 140, y: 30, "text-anchor": "middle" }, svg); t1.textContent = "14.5u · 276 mm";
  el("path", { class: "dimline", d: "M60 110l40 -30h70" }, svg);
  el("circle", { cx: 60, cy: 110, r: 2.5, class: "dot" }, svg);
  const t2 = el("text", { class: "dimtext lit", x: 176, y: 84 }, svg); t2.textContent = "03 TRIGGER QUEUE";
  const rows = [["SWITCH", "Creamy", "KIND", "Linear"], ["ENGINE", "~1.3 ms", "SCALE", "1u = 19.05 mm"]];
  const x0 = 30, y0 = 132, w = [56, 64, 46, 110], h = 22;
  rows.forEach((row, ri) => {
    let x = x0;
    row.forEach((cell, ci) => {
      el("rect", { x, y: y0 + ri * h, width: w[ci], height: h, class: "cell" }, svg);
      const t = el("text", { x: x + 6, y: y0 + ri * h + 15, class: ci % 2 ? "cellv" : "cellk" }, svg);
      t.textContent = cell;
      x += w[ci];
    });
  });
}

// ---------- Press: cap + spring plot ----------
{
  const svg = fig("press");
  const cam = new Camera({ scale: 70 });
  svg.setAttribute("viewBox", "-20 -90 380 170");
  const g = el("g", { class: "mk press-cap", transform: "translate(10 0)" }, svg);
  el("rect", { x: -10, y: -90, width: 120, height: 170, fill: "transparent" }, g);
  // Plot: press value over time for one tap.
  const plot = el("g", { transform: "translate(150 -60)" }, svg);
  el("path", { class: "dimline", d: "M0 0V100H190" }, plot);
  const lbl = (x, y, s, a = "start") => { const t = el("text", { class: "dimtext", x, y, "text-anchor": a }, plot); t.textContent = s; };
  lbl(-4, 4, "up", "end"); lbl(-4, 74, "down", "end"); lbl(190, 116, "300 ms", "end"); lbl(0, 116, "0");
  // Simulate the same springs the keyboard uses: down for 90 ms, then release.
  const pts = [];
  let p = 0, v = 0;
  for (let i = 0; i <= 300; i++) {
    const st = { p, v }; spring(st, i < 90 ? 1 : 0, 0.001); p = st.p; v = st.v;
    pts.push([i / 300 * 190, 4 + p * 70]);
  }
  el("path", { class: "curve", d: pathOf(pts, false) }, plot);
  const marker = el("path", { class: "dimline", d: "" }, plot);
  // The cap itself.
  let pv = 0, vv = 0, tgt = 0, raf = 0, last = 0, t0 = 0;
  const draw = () => drawMark(g, cam, pv * 1.4);
  const step = (t) => {
    raf = 0;
    const dt = Math.min(0.04, (t - (last || t)) / 1000) || 1 / 60; last = t;
    const st = { p: pv, v: vv }; spring(st, tgt, dt); pv = st.p; vv = st.v;
    const el2 = Math.min(300, t - t0);
    marker.setAttribute("d", `M${(el2 / 300 * 190).toFixed(1)} 0V100`);
    if (Math.abs(tgt - pv) < 0.002 && Math.abs(vv) < 0.01 && t - t0 > 300) { pv = tgt; vv = 0; last = 0; marker.setAttribute("d", ""); } else raf = requestAnimationFrame(step);
    draw();
  };
  const tap = () => {
    finish(svg); // a press completes the drawing first
    audio.ensureContext(); audio.press("KeyJ", "down");
    t0 = performance.now(); tgt = 1;
    setTimeout(() => { tgt = 0; audio.press("KeyJ", "up"); if (!raf && !reduced) raf = requestAnimationFrame(step); }, 90);
    if (reduced) { pv = 1; draw(); setTimeout(() => { pv = 0; draw(); }, 90); return; }
    if (!raf) raf = requestAnimationFrame(step);
  };
  const btn = $("[data-press-fig]");
  btn.addEventListener("pointerdown", (e) => { e.preventDefault(); tap(); });
  btn.addEventListener("click", (e) => { if (e.detail === 0) tap(); }); // Enter / Space
  draw();
}

$$("[data-fig]").forEach(trackScale);

// Reveal on scroll: text rises in as it arrives, and every figure draws
// itself. The hero's headline enters by CSS.
reveal($$(".sec-head > *, .principles > li, .mark-tile, .rules > div, .role, .spec-fig, .sw-row > figure, .swatches + .fine, .specimen, .specs > div, .voice, .footer-brand > *, .credits"));
reveal($$("[data-fig], .role svg"), { draw: true });

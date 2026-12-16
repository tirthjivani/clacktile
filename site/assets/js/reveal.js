// Scroll reveal, shared by the homepage and the brand page. Text fades in and
// rises into place. Line drawings draw themselves: strokes first, then their
// faces, hatches and labels. Each runs once, as it comes into view, and a
// group that arrives together moves in a diagonal wave, row by row.
//
// Only opacity, translate, stroke-dashoffset and fill-opacity animate, so
// nothing shifts and screen readers always get the content. The hidden state
// is set here, so without JS, or with reduced motion, everything is simply
// there. The hero headlines enter by CSS instead (see "rise" in site.css).

const EASE = "cubic-bezier(0.2, 0.8, 0.2, 1)"; // --ease in site.css
const PEN = "cubic-bezier(0.45, 0.05, 0.25, 1)"; // a pen: speeds up, then settles
const RISE = 14, TEXT_MS = 650, STEP_MS = 75, MAX_STEPS = 10, HOST_LAG_MS = 120;
const STROKE_MS = 750, SPREAD_MS = 420, FACE_MS = 450, LABEL_MS = 500;
const SHAPES = "path, line, polyline, polygon, rect, circle, ellipse, text";

const motion = matchMedia("(prefers-reduced-motion: reduce)");
const items = new Map(); // element -> its reveal state
const waits = new WeakMap(); // element -> { promise, resolve }, for drawn()
const handled = new WeakSet(); // shapes already drawn in, or set to draw
let io = null, scratch = null;

/**
 * Hides the nodes until they scroll into view, then reveals them. With
 * { draw: true } each node is an <svg> that draws itself. Pass
 * { inMarkup: true } for a drawing written in the HTML: like text, it is
 * then left alone if the page has already shown it.
 */
export function reveal(nodes, { draw = false, inMarkup = false } = {}) {
  const painted = performance.getEntriesByName?.("first-contentful-paint").length > 0;
  for (const el of nodes) {
    if (items.has(el)) continue;
    const it = { el, draw, state: "wait", anims: [] };
    items.set(el, it);
    if (motion.matches || !("IntersectionObserver" in window)) { done(it); continue; }
    const r = el.getBoundingClientRect();
    const above = r.bottom <= 0, inView = !above && r.top < innerHeight;
    // Already behind the reader, or already seen: keep it as it is. A drawing
    // made by script was empty until now, so it can still draw itself.
    if (above || (inView && painted && (!draw || inMarkup))) { done(it); continue; }
    it.opacity = el.style.getPropertyValue("opacity");
    el.style.setProperty("opacity", "0");
    observer().observe(el);
  }
}

/** Resolves once the drawing has drawn itself (at once with reduced motion). */
export function drawn(el) {
  if (!waits.has(el)) { let resolve; const promise = new Promise((r) => { resolve = r; }); waits.set(el, { promise, resolve }); }
  const it = items.get(el);
  if (it && it.state === "done") waits.get(el).resolve();
  return waits.get(el).promise;
}

/**
 * Draws shapes added to a drawing after its reveal began, on the drawing's
 * own schedule. Call it in the same task that adds them. A drawing still
 * waiting picks them up itself when it plays.
 */
export function added(svg) {
  const it = items.get(svg);
  if (!it || it.state === "wait" || motion.matches) return;
  const parts = collect(svg.querySelectorAll(SHAPES));
  if (!parts.strokes.length && !parts.marks.length) return;
  it.anims.push(...animate(parts, Math.max(0, (it.start || 0) - performance.now())));
}

/** Ends a drawing's reveal at once, for example when someone presses it. */
export function finish(el) {
  const it = items.get(el);
  if (!it || it.state === "done") return;
  if (it.state === "wait") { io.unobserve(el); show(it); done(it); return; }
  for (const a of it.anims) a.finish();
}

function observer() {
  if (io) return io;
  io = new IntersectionObserver(onIntersect, { threshold: [0, 0.15, 0.3] });
  // Turning motion off mid-page, or printing, shows whatever is still waiting.
  const all = () => { for (const it of items.values()) if (it.state !== "done") finish(it.el); };
  motion.addEventListener?.("change", () => { if (motion.matches) all(); });
  addEventListener("beforeprint", all);
  return io;
}

function onIntersect(entries) {
  const go = [];
  for (const e of entries) {
    const it = items.get(e.target);
    if (!it || it.state !== "wait") continue;
    const rootH = e.rootBounds ? e.rootBounds.height : innerHeight;
    // About 15% in view (or a good slice of something tall).
    if (e.isIntersecting && (e.intersectionRatio >= 0.149 || e.intersectionRect.height >= rootH * 0.25)) go.push({ it, r: e.boundingClientRect });
  }
  // Anything scrolled past unseen (a jump to an anchor, a fast fling) is
  // simply shown, so scrolling back finds it in place.
  for (const it of items.values()) {
    if (it.state === "wait" && it.el.getBoundingClientRect().bottom <= 0) { io.unobserve(it.el); show(it); done(it); }
  }
  if (!go.length) return;
  // Rows top to bottom, each left to right. Each row starts a step after the
  // one above, so a grid arrives as a diagonal wave and a list in sequence.
  go.sort((a, b) => a.r.top - b.r.top || a.r.left - b.r.left);
  let row = -1, rowTop = -Infinity, col = 0;
  for (const g of go) {
    if (g.r.top > rowTop + 24) { row++; rowTop = g.r.top; col = 0; }
    g.step = Math.min(row + col++, MAX_STEPS);
  }
  go.sort((a, b) => a.step - b.step || a.r.left - b.r.left);
  const delays = new Map();
  for (const { it, step } of go) {
    // A drawing follows the card or row that holds it, if both arrive together.
    let host = it.el.parentElement;
    while (host && !items.has(host)) host = host.parentElement;
    const d = host && delays.has(host) ? delays.get(host) + HOST_LAG_MS : step * STEP_MS;
    delays.set(it.el, d);
    play(it, d);
  }
}

function play(it, delay) {
  io.unobserve(it.el);
  it.state = "play";
  it.start = performance.now() + delay;
  if (it.draw) {
    // Measure while the drawing is still hidden, then show it and start every
    // line in the same task, so it never flashes complete.
    const parts = collect(it.el.querySelectorAll(SHAPES));
    show(it);
    it.anims = animate(parts, delay);
  } else {
    it.anims = [it.el.animate([{ opacity: 0, translate: `0 ${RISE}px`, offset: 0 }], { duration: TEXT_MS, delay, easing: EASE, fill: "backwards" })];
    show(it);
  }
  settle(it);
}

// Waits for every animation of an item, including lines added while it drew.
function settle(it) {
  const n = it.anims.length;
  Promise.all(it.anims.map((a) => a.finished.catch(() => {}))).then(() => {
    if (it.anims.length > n) settle(it); else done(it);
  });
}

function show(it) {
  if (it.opacity) it.el.style.setProperty("opacity", it.opacity);
  else it.el.style.removeProperty("opacity");
}

function done(it) {
  it.state = "done";
  it.anims = [];
  if (it.draw) {
    // Whatever is there now counts as drawn; added() draws only what comes later.
    for (const s of it.el.querySelectorAll(SHAPES)) handled.add(s);
    it.el.classList.add("drawn");
  }
  drawn(it.el);
}

// Sorts a drawing's shapes into solid strokes to draw, and the rest (labels,
// dashed guides, hatches, dots) to fade in once the lines are down.
function collect(nodes) {
  const strokes = [], marks = [];
  for (const el of nodes) {
    if (handled.has(el) || el.closest("defs, pattern, mask, clipPath, marker, symbol")) continue;
    handled.add(el);
    const cs = getComputedStyle(el);
    if (cs.display === "none" || cs.visibility === "hidden") continue;
    const filled = cs.fill !== "none" && cs.fill !== "rgba(0, 0, 0, 0)" && cs.fill !== "transparent";
    if (el.localName === "text") { marks.push(el); continue; }
    const stroked = cs.stroke !== "none" && parseFloat(cs.strokeWidth) > 0;
    const len = stroked && cs.strokeDasharray === "none" ? lengths(el, cs) : null;
    if (len) strokes.push({ el, ...len, face: filled });
    else if (stroked || filled) marks.push(el);
  }
  // Labels and guides fade in top to bottom, like the text around them,
  // whatever order the drawing made them in.
  const top = new Map(marks.map((el) => [el, el.getBoundingClientRect().top]));
  marks.sort((a, b) => top.get(a) - top.get(b));
  return { strokes, marks };
}

// The longest subpath, in the units the dashes are drawn in. A path restarts
// its dash pattern at each subpath, so that one sets the pace. Lines with
// vector-effect: non-scaling-stroke are dashed in screen pixels.
function lengths(el, cs) {
  let user = 0;
  try {
    const d = el.localName === "path" ? el.getAttribute("d") || "" : "";
    const subs = d.split(/(?=[Mm])/);
    if (subs.length > 1) {
      if (!scratch) {
        const svg = document.createElementNS("http://www.w3.org/2000/svg", "svg");
        svg.setAttribute("aria-hidden", "true");
        svg.style.cssText = "position:absolute;width:0;height:0;overflow:hidden;pointer-events:none";
        scratch = document.createElementNS("http://www.w3.org/2000/svg", "path");
        svg.appendChild(scratch);
        document.body.appendChild(svg);
      }
      // A relative move (an icon's "m") only means something after the
      // subpaths before it, so those are kept, and their length taken off.
      let path = "", before = 0;
      for (const s of subs) {
        if (s[0] === "M") { path = ""; before = 0; }
        path += s;
        scratch.setAttribute("d", path);
        const total = scratch.getTotalLength();
        user = Math.max(user, total - before);
        before = total;
      }
    } else user = el.getTotalLength();
  } catch (_) { return null; }
  if (!(user > 0.5)) return null;
  const m = el.getScreenCTM();
  const k = m ? Math.max(Math.hypot(m.a, m.b), Math.hypot(m.c, m.d)) : 1;
  const len = (cs.vectorEffect === "non-scaling-stroke" ? user * k : user) + 2;
  return { len, gap: 2 * Math.max(len, user) + 100 };
}

function animate({ strokes, marks }, delay) {
  const anims = [], n = strokes.length;
  const spread = n > 1 ? Math.min(SPREAD_MS, 45 * (n - 1)) : 0;
  strokes.forEach(({ el, len, gap, face }, i) => {
    const t = delay + (n > 1 ? (spread * i) / (n - 1) : 0);
    el.style.setProperty("stroke-dasharray", `${len.toFixed(1)}px ${gap.toFixed(1)}px`);
    const a = el.animate([{ strokeDashoffset: `${(len + 4).toFixed(1)}px` }, { strokeDashoffset: "0px" }], { duration: STROKE_MS, delay: t, easing: PEN, fill: "backwards" });
    const clear = () => el.style.removeProperty("stroke-dasharray");
    a.finished.then(clear, clear);
    anims.push(a);
    if (face) anims.push(el.animate([{ fillOpacity: 0, offset: 0 }], { duration: FACE_MS, delay: t + STROKE_MS * 0.55, easing: EASE, fill: "backwards" }));
  });
  const after = delay + spread + STROKE_MS * 0.6;
  marks.forEach((el, i) => anims.push(el.animate([{ opacity: 0, offset: 0 }], { duration: LABEL_MS, delay: after + Math.min(i, 8) * 30, easing: EASE, fill: "backwards" })));
  return anims;
}

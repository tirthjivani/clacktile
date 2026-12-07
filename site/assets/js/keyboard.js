// The hero keyboard: a line drawing of a MacBook-layout mechanical keyboard
// in orthographic 3D. Keys sink when clicked, dragged across or typed; the
// view orbits when the background is dragged; every press sends a dashed
// ripple across the ground grid. Scrolling the page moves the drawing between
// two framings, the hero and the play view, and the visitor's own turn is
// added on top of that.
//
// Drawn as two stacked SVGs sharing one viewBox: `ground` (grid, construction
// lines, shadow, ripples; faded at the edges with a CSS mask) and `model`
// (case and keys, painted back to front). Strokes use
// vector-effect: non-scaling-stroke, so lines stay hairlines at any size.
//
// The stage can show another machine in the keyboard's place: setModel()
// crossfades to the typewriter (typewriter.js). Camera, framing, orbit,
// ripples and the key springs belong to the stage; each model brings its own
// geometry, paint order and drawing.

import { Camera, ISO_PITCH, block, roundRect, circle, projectRing, pathOf, lineOf, bounds, hull } from "./iso.js";
import { KEYS, WIDTH, DEPTH } from "./layout.js";
import { el, setOnce, matrixOf, CAP, clamp } from "./svg.js";
import { TypewriterModel } from "./typewriter.js";

const GAP = 0.1, CAP_H = 0.42, TAPER = 0.085, TRAVEL = 0.24;
const SIDE = 0.42, FRONT = 0.45, BACK = 0.95, CASE_H = 0.72;
const SCALE = 40; // viewBox units per 1u at scale 1
const WORD = 0.16, WORD_PAD = 0.1; // corner words on modifier keys: size and inset, in u
// Orbit limits: from past the left side, round the front, to the front
// right; and from low down to straight above.
const YAW = [-135, 45], PITCH = [12, 88];
const HOME = { yaw: -45, pitch: ISO_PITCH }, NARROW_HOME = { yaw: -14, pitch: 54 };
// The case's corners: everything drawn fits inside them.
const X0 = -SIDE, X1 = WIDTH + SIDE, Y0 = -BACK, Y1 = DEPTH + FRONT, ZT = CASE_H + CAP_H;
const BOX = [[X0, Y0, 0], [X1, Y0, 0], [X0, Y1, 0], [X1, Y1, 0], [X0, Y0, ZT], [X1, Y0, ZT], [X0, Y1, ZT], [X1, Y1, ZT]];
const ARROWS = new Set(["ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight"]);
const GLYPH = { MetaLeft: "⌘", MetaRight: "⌘", AltLeft: "⌥", AltRight: "⌥", ControlLeft: "⌃", ShiftLeft: "⇧", ShiftRight: "⇧", CapsLock: "⇪", Tab: "⇥", Enter: "↩", Backspace: "⌫" };
const SWAP_MS = 300; // the crossfade between keyboard and typewriter

export class Keyboard3D {
  /**
   * frames(width, height) -> {hero, play}: where the keyboard sits, in CSS px
   * of the stage, at the top of the page (hero) and once scrolled into play.
   * Each is {yaw, pitch, region: {x, y, w, h}}: the angle, and the part of
   * the stage the keyboard should fill (the rest is grid). setProgress(0..1)
   * moves between them.
   *
   * hero.avoid [{x, y, w, h}], or null: things the keyboard must never cover
   * (the hero buttons, the corner controls). The fit shrinks until it clears
   * them, whatever the angle.
   *
   * Pages with one framing can pass region(width, height) and avoid() instead.
   */
  constructor(stage, { onKey, reducedMotion = false, frames, region, avoid } = {}) {
    this.stage = stage;
    this.onKey = onKey || (() => {});
    this.reduced = reducedMotion;
    if (!frames) {
      const reg = region || ((w, h) => ({ x: w * 0.04, y: h * 0.06, w: w * 0.92, h: h * 0.88 }));
      frames = (w, h) => {
        const keep = avoid ? avoid() : null;
        const f = { ...(w < 640 ? NARROW_HOME : HOME), region: reg(w, h), avoid: keep ? [keep] : null };
        return { hero: f, play: f };
      };
    }
    this.frames = frames;
    this.progress = 0;
    // The visitor's own turn, added to the angle the page sets. It stays
    // until reset() eases it back to zero.
    this.offset = { yaw: 0, pitch: 0 };
    this.cam = new Camera({ scale: SCALE });
    this.view = { yaw: this.cam.yaw, pitch: this.cam.pitch };
    this.vel = { yaw: 0, pitch: 0 };
    this.ripples = [];
    this.led = 0;
    this.color = "#f5d6a8";
    this.dirty = true;
    this.raf = 0;
    this.build();
    // The machine on the stage, and the one fading out while they swap.
    this.models = {};
    this.m = this.modelFor("keyboard");
    this.show(this.m, 1);
    this.swap = null;
    this.bind();
    this.render(performance.now());
  }

  /** The keys of the machine on the stage. */
  get keys() { return this.m.keys; }
  get byCode() { return this.m.byCode; }
  get modelName() { return this.m.name; }

  modelFor(name) {
    if (!this.models[name]) {
      const m = this.models[name] = name === "typewriter" ? new TypewriterModel(this) : new KeyboardModel(this);
      m.setColor(this.color);
      this.show(m, 0);
    }
    return this.models[name];
  }

  /** Shows a machine at some opacity; 0 takes it off the stage (and out of hit testing). */
  show(m, o) {
    m.o = o;
    for (const g of [m.gGround, m.gModel]) {
      g.style.display = o > 0 ? "" : "none";
      g.style.opacity = o >= 1 ? "" : o.toFixed(3);
    }
  }

  /**
   * Puts another machine on the stage: "keyboard" or "typewriter". The two
   * crossfade (at once with reduced motion, or with instant) while the
   * framing moves from one to the other; the angle and the visitor's turn
   * stay as they are.
   */
  setModel(name, { instant = false } = {}) {
    const next = this.modelFor(name);
    if (next === this.m) return;
    const prev = this.m;
    // Keys held through the swap (Shift, say) stay held on the new machine.
    const holding = prev.keys.filter((k) => k.held).map((k) => k.code);
    this.releaseAll();
    if (this.swap && this.swap.from !== next) this.show(this.swap.from, 0);
    if (this.swap) this.swap.from.gModel.style.pointerEvents = "";
    this.swap = null;
    this.m = next;
    next.stale = true;
    for (const code of holding) {
      const k = next.byCode.get(code);
      if (k && !k.held) { k.held = true; k.target = 1; k.el.classList.add("down"); }
    }
    if (instant || this.reduced) {
      this.show(prev, 0);
      this.show(next, 1);
    } else {
      this.show(next, Math.max(next.o, 0.001));
      prev.gModel.style.pointerEvents = "none";
      this.swap = { from: prev, fromO: prev.o, toO: next.o, t0: performance.now(), e: 0 };
    }
    this._fitDirty = true;
    this.invalidate();
  }

  // ---------- DOM ----------

  build() {
    this.ground = el("svg", { class: "kb-ground", "aria-hidden": "true", preserveAspectRatio: "none" });
    this.model = el("svg", { class: "kb-model", "aria-hidden": "true", preserveAspectRatio: "none" });
    const defs = el("defs", {}, this.ground);
    const hatch = el("pattern", { id: "kb-hatch", width: 3.2, height: 3.2, patternUnits: "userSpaceOnUse", patternTransform: "rotate(-30)" }, defs);
    el("line", { x1: 0, y1: 0, x2: 0, y2: 3.2, class: "hatch-line" }, hatch);

    this.gGrid = el("path", { class: "grid" }, this.ground);
    this.gGridMajor = el("path", { class: "grid major" }, this.ground);
    // Each machine's own ground (guides, shadow, dimension) goes in here.
    this.groundSlot = el("g", {}, this.ground);
    this.gRipples = el("g", { class: "ripples" }, this.ground);
    this.ripplePool = [];
    this.stage.append(this.ground, this.model);
  }

  bind() {
    const m = this.model;
    // One entry per pointer pressing keys, so two fingers never strand a key.
    //   {code, pending, x0, y0, timer}: `pending` is a touch that has not yet
    //   shown whether it is a tap/glide (press) or a scroll (ignore).
    const glides = new Map();
    let orbit = null; // pointer orbiting: {id, x, y, t, touch}

    const keyAt = (x, y) => {
      const t = document.elementFromPoint(x, y);
      const g = t && t.closest && t.closest(".kb-model .key");
      return g ? g.dataset.code : null;
    };
    const press = (gl) => { gl.pending = false; gl.at = performance.now(); clearTimeout(gl.timer); if (gl.code) this.down(gl.code, "pointer"); };

    m.addEventListener("pointerdown", (e) => {
      if (e.button !== 0) return;
      const g = e.target.closest(".key");
      if (g) {
        e.preventDefault();
        const touch = e.pointerType === "touch";
        const gl = { code: g.dataset.code, touch, pending: touch, x0: e.clientX, y0: e.clientY, timer: 0, at: 0 };
        glides.set(e.pointerId, gl);
        // A finger may be starting a scroll: wait a moment (or for sideways
        // movement) before the key goes down. Mouse and pen press at once.
        if (gl.pending) gl.timer = setTimeout(() => { if (gl.pending && glides.get(e.pointerId) === gl) press(gl); }, 110);
        else press(gl);
        return;
      }
      orbit = { id: e.pointerId, x: e.clientX, y: e.clientY, t: performance.now(), touch: e.pointerType === "touch" };
      this.vel.yaw = this.vel.pitch = 0;
      this._tween = null; // a drag takes over from any eased turn
      this.stage.classList.add("orbiting");
      try { m.setPointerCapture(e.pointerId); } catch (_) {}
    });

    window.addEventListener("pointermove", (e) => {
      const gl = glides.get(e.pointerId);
      if (gl) {
        if (gl.pending) {
          const dx = e.clientX - gl.x0, dy = e.clientY - gl.y0;
          if (Math.abs(dy) > 8 && Math.abs(dy) > Math.abs(dx)) { clearTimeout(gl.timer); glides.delete(e.pointerId); return; } // a scroll
          if (Math.abs(dx) <= 6) return;
          press(gl);
        }
        // A finger glides sideways only; vertical movement belongs to scrolling.
        if (gl.touch && Math.abs(e.clientY - gl.y0) > Math.abs(e.clientX - gl.x0)) return;
        const code = keyAt(e.clientX, e.clientY);
        if (code !== gl.code) {
          if (gl.code) this.up(gl.code, "pointer");
          gl.code = code;
          if (code) this.down(code, "pointer");
        }
      } else if (orbit && e.pointerId === orbit.id) {
        const now = performance.now(), dt = Math.max(8, now - orbit.t);
        // The drawing follows the pointer: drag right and its near side moves
        // right, drag down and it tips its top toward you. A finger turns it
        // sideways only, since moving up and down scrolls the page.
        const dYaw = -(e.clientX - orbit.x) * 0.22, dPitch = orbit.touch ? 0 : (e.clientY - orbit.y) * 0.18;
        this.turn(dYaw, dPitch);
        // Fling: degrees per frame, capped so a fast flick cannot spin it away.
        this.vel.yaw = clamp(dYaw / dt * 16, -2.5, 2.5);
        this.vel.pitch = clamp(dPitch / dt * 16, -2, 2);
        orbit.x = e.clientX; orbit.y = e.clientY; orbit.t = now;
        this.invalidate();
      }
    }, { passive: true });

    const end = (e) => {
      const gl = glides.get(e.pointerId);
      if (gl) {
        glides.delete(e.pointerId);
        clearTimeout(gl.timer);
        if (gl.pending) {
          // A quick tap that never moved: press and release now.
          if (e.type === "pointerup" && gl.code) { const c = gl.code; this.down(c, "pointer"); setTimeout(() => this.up(c, "pointer"), 70); }
        } else if (gl.code) {
          // A scroll that cancels a press it just made: release silently.
          const quiet = e.type === "pointercancel" && gl.touch && performance.now() - gl.at < 250;
          this.up(gl.code, quiet ? "key" : "pointer");
          if (quiet) this.onKey(gl.code, "cancel");
        }
      }
      if (orbit && e.pointerId === orbit.id) {
        // Let go after holding still: no fling.
        if (performance.now() - orbit.t > 60) this.vel.yaw = this.vel.pitch = 0;
        orbit = null;
        this.stage.classList.remove("orbiting");
        this.invalidate();
      }
    };
    window.addEventListener("pointerup", end);
    window.addEventListener("pointercancel", end);
    // Losing the window or the tab must never leave a key down.
    const dropAll = () => {
      for (const [, gl] of glides) { clearTimeout(gl.timer); if (!gl.pending && gl.code) this.up(gl.code, "pointer"); }
      glides.clear();
      this.releaseAll();
    };
    window.addEventListener("blur", dropAll);
    document.addEventListener("visibilitychange", () => { if (document.hidden) dropAll(); });

    m.addEventListener("pointerover", (e) => {
      const g = e.target.closest(".key");
      if (this._hover && this._hover !== g) this._hover.classList.remove("hover");
      this._hover = g;
      if (g) g.classList.add("hover");
    });
    m.addEventListener("pointerleave", () => { if (this._hover) this._hover.classList.remove("hover"); this._hover = null; });
    m.addEventListener("dblclick", (e) => { if (!e.target.closest(".key")) this.reset(); });

    this._ro = new ResizeObserver(() => { this.dirtyLayout = true; this.invalidate(); });
    this._ro.observe(this.stage);
  }

  // ---------- Input ----------

  /**
   * source: "pointer" (sound plays through onKey), "key" (already handled), "ghost" (silent).
   * print: false for a shortcut (Cmd, Ctrl or Alt held): the key moves, the typewriter prints nothing.
   */
  down(code, source = "key", { print = true } = {}) {
    const m = this.m, k = m.byCode.get(code);
    if (k) {
      if (k.held) return;
      k.held = true;
      k.target = 1;
      k.lit = 1;
      k.el.classList.add("down");
      if (!this.reduced) {
        this.ripples.push({ x: k.x + k.w / 2, y: k.y + k.d / 2, t: performance.now(), ghost: source === "ghost" });
        if (this.ripples.length > 14) this.ripples.shift();
      }
      this.led = 1;
    }
    // The typewriter prints what is typed, drawn key or not.
    if (print && m.type && m.type(code, k)) this.led = 1;
    if (source === "pointer") this.onKey(code, "down");
    this.invalidate();
  }

  up(code, source = "key") {
    const k = this.m.byCode.get(code);
    if (k) {
      if (!k.held) return;
      k.held = false;
      k.target = 0;
      k.el.classList.remove("down");
    }
    if (source === "pointer") this.onKey(code, "up");
    this.invalidate();
  }

  releaseAll() {
    for (const k of this.m.keys) if (k.held) this.up(k.code, "key");
  }

  setColor(c) {
    this.color = c;
    for (const name in this.models) this.models[name].setColor(c);
  }

  /** 0 is the hero framing, 1 the play framing; anything between blends them. */
  setProgress(p) {
    p = clamp(p, 0, 1);
    if (p === this.progress) return;
    this.progress = p;
    this.invalidate();
  }

  /** Asks frames() again on the next frame (after the page around it moved). */
  refit() {
    this.dirtyLayout = true;
    this.invalidate();
  }

  /** The angle the page sets, before the visitor's own turn. */
  base() {
    const { hero, play } = this.fr, e = ease(this.progress);
    return { yaw: hero.yaw + (play.yaw - hero.yaw) * e, pitch: hero.pitch + (play.pitch - hero.pitch) * e };
  }

  /** Adds to the visitor's turn, keeping the view inside the orbit limits. */
  turn(dYaw, dPitch) {
    const b = this.base(), o = this.offset;
    o.yaw = clamp(b.yaw + o.yaw + dYaw, YAW[0], YAW[1]) - b.yaw;
    o.pitch = clamp(b.pitch + o.pitch + dPitch, PITCH[0], PITCH[1]) - b.pitch;
    this.invalidate();
  }

  /** Eases the visitor's turn back to none: the view follows the page again. */
  reset() {
    this.tweenOffset({ yaw: 0, pitch: 0 }, this.reduced ? 1 : 700);
  }

  /** Turns the view by some degrees of yaw and pitch, eased (for the orbit buttons). */
  orbitBy(dYaw, dPitch = 0) {
    // Quick presses add up: step on from where the last one was heading.
    const b = this.base(), o = this._tween ? this._tweenTo : this.offset;
    this.tweenOffset({
      yaw: clamp(b.yaw + o.yaw + dYaw, YAW[0], YAW[1]) - b.yaw,
      pitch: clamp(b.pitch + o.pitch + dPitch, PITCH[0], PITCH[1]) - b.pitch,
    }, this.reduced ? 1 : 380);
  }

  tweenOffset(to, dur, power = 3) {
    const from = { ...this.offset }, t0 = performance.now();
    this.vel.yaw = this.vel.pitch = 0;
    this._tweenTo = to;
    this._tween = (now) => {
      const a = Math.min(1, (now - t0) / dur), e = 1 - Math.pow(1 - a, power);
      this.offset.yaw = from.yaw + (to.yaw - from.yaw) * e;
      this.offset.pitch = from.pitch + (to.pitch - from.pitch) * e;
      if (a >= 1) this._tween = null;
    };
    this.invalidate();
  }

  /** Entrance: the view settles from above while the keys rise in a wave. */
  intro() {
    if (this.reduced) return Promise.resolve();
    this.offset = { yaw: -22, pitch: 26 };
    const keys = this.m.keys;
    for (const k of keys) { k.p = 1.6; k.v = 0; k.target = 1.6; }
    for (const k of keys) {
      const delay = 120 + (k.x + k.y * 1.6) * 34;
      setTimeout(() => { if (!k.held) k.target = 0; this.invalidate(); }, delay);
    }
    this.tweenOffset({ yaw: 0, pitch: 0 }, 1500, 4);
    return new Promise((r) => setTimeout(r, 1500));
  }

  /** Types a word on the drawing, silently: a hint that the keys are live. */
  ghostType(text, spacing = 120) {
    if (this.reduced) return;
    [...text].forEach((ch, i) => {
      const code = ch === " " ? "Space" : "Key" + ch.toUpperCase();
      setTimeout(() => this.down(code, "ghost"), i * spacing);
      setTimeout(() => this.up(code, "ghost"), i * spacing + 90);
    });
  }

  // ---------- Frame loop ----------

  invalidate() {
    this.dirty = true;
    if (!this.raf) this.raf = requestAnimationFrame((t) => this.frame(t));
  }

  /** Draws now instead of on the next frame, if a draw is waiting (for scroll work already inside a frame). */
  flush(now = performance.now()) {
    if (!this.raf) return;
    cancelAnimationFrame(this.raf);
    this.frame(now);
  }

  /** The machines being drawn: the one on the stage, and one fading out. */
  shown() {
    return this.swap ? [this.swap.from, this.m] : [this.m];
  }

  frame(now) {
    this.raf = 0;
    // A second draw in the same frame (see flush) moves nothing on.
    const dt = this._t ? Math.min(0.05, Math.max(0, now - this._t) / 1000) : 1 / 60;
    this._t = now;
    let busy = false;

    if (this._tween) { this._tween(now); busy = true; }
    // Orbit inertia.
    if (Math.abs(this.vel.yaw) + Math.abs(this.vel.pitch) > 0.01 && !this.stage.classList.contains("orbiting")) {
      this.turn(this.vel.yaw, this.vel.pitch);
      this.vel.yaw *= 0.86; this.vel.pitch *= 0.86;
      busy = true;
    }

    // Crossfade between machines.
    const s = this.swap;
    if (s) {
      const a = Math.min(1, Math.max(0, now - s.t0) / SWAP_MS);
      s.e = a * a * (3 - 2 * a);
      this.show(this.m, s.toO + (1 - s.toO) * s.e);
      this.show(s.from, s.fromO * (1 - s.e));
      if (a >= 1) {
        s.from.gModel.style.pointerEvents = "";
        this.swap = null;
        this._fitDirty = true;
      }
      busy = true;
    }

    // Key springs, chosen by what the key is doing (not by direction, so the
    // release spring runs through its overshoot): stiff and critically damped
    // going down, softer with one bounce coming back up.
    for (const m of this.shown()) {
      for (const k of m.keys) {
        const down = k.target > 0.5;
        const kk = down ? 9000 : 900, c = 2 * Math.sqrt(kk) * (down ? 1 : 0.42);
        if (this.reduced) { if (k.p !== k.target) k.changed = true; k.p = k.target; k.v = 0; }
        else {
          const steps = Math.max(2, Math.ceil(dt / 0.004)), h = dt / steps; // stable for the stiff spring
          for (let i = 0; i < steps; i++) {
            const a = kk * (k.target - k.p) - c * k.v;
            k.v += a * h; k.p += k.v * h;
          }
        }
        if (Math.abs(k.target - k.p) > 0.002 || Math.abs(k.v) > 0.01) { busy = true; k.moving = true; }
        else if (k.moving) { k.p = k.target; k.v = 0; k.moving = false; k.changed = true; }
        if (!k.held && k.lit > 0) { k.lit = Math.max(0, k.lit - dt * 3.5); busy = true; }
      }
      // The machine's own moving parts (the typewriter's carriage).
      if (m.tick && m.tick(now)) busy = true;
    }
    if (this.led > 0) { this.led = Math.max(0, this.led - dt * 4); busy = true; }
    if (this.ripples.length) busy = true;

    this.render(now);
    if (busy) this.invalidate();
    else this._t = 0; // the next frame after a pause starts with a normal dt
  }

  render(now) {
    const cam = this.cam, relayout = this.dirtyLayout !== false;
    if (relayout) {
      this.W = Math.max(1, this.stage.clientWidth);
      this.H = Math.max(1, this.stage.clientHeight);
      this.fr = this.frames(this.W, this.H);
    }
    const b = this.base(), e = ease(this.progress);
    this.view = {
      yaw: clamp(b.yaw + this.offset.yaw, YAW[0], YAW[1]),
      pitch: clamp(b.pitch + this.offset.pitch, PITCH[0], PITCH[1]),
    };
    // A new angle redraws everything; a new framing only moves the viewBox.
    const camChanged = cam.yaw !== this.view.yaw || cam.pitch !== this.view.pitch || relayout;
    if (camChanged) {
      cam.set(this.view.yaw, this.view.pitch);
      this.layoutGround();
      for (const name in this.models) this.models[name].stale = true;
    }
    const shown = this.shown();
    for (const m of shown) {
      const fresh = m.stale;
      if (fresh) { m.layout(cam); m.stale = false; }
      for (const k of m.keys) {
        if (fresh || k.moving || k.changed) { m.drawKey(k); k.changed = false; }
        k.el.style.setProperty("--lit", k.lit.toFixed(3));
      }
      if (m.draw) m.draw(fresh);
    }
    if (camChanged || e !== this._e || this.swap || this._fitDirty) { this.fit(e); this._e = e; this._fitDirty = false; }
    this.dirtyLayout = false;
    this.m.setLed(this.led);
    this.drawRipples(now);
  }

  // Where the drawing sits on the stage: fitted into the hero and the play
  // region at the current angle, then blended by scroll progress. The
  // viewBox matches the stage's aspect exactly, so the grid fills the rest.
  // While two machines swap, the grid glides from one framing to the other
  // and each machine stays pinned to its own, so neither grows past it.
  fit(e) {
    const W = this.W, H = this.H, a = this.m;
    let p = this.place(a, e);
    if (this.swap) {
      const b = this.swap.from, q = this.place(b, e), s = this.swap.e;
      const k = Math.exp(Math.log(q.k) + (Math.log(p.k) - Math.log(q.k)) * s);
      const mix = (key) => q[key] + (p[key] - q[key]) * s;
      // Blend the stage-centre's position in the drawing, so the view glides.
      const cx = mix("cx"), cy = mix("cy");
      const v = { k, vx: cx - W / 2 / k, vy: cy - H / 2 / k, gx: mix("gx"), gy: mix("gy") };
      pin(a, p, v);
      pin(b, q, v);
      p = v;
    } else if (a.pinned) pin(a, null);
    const vb = `${p.vx.toFixed(2)} ${p.vy.toFixed(2)} ${(W / p.k).toFixed(2)} ${(H / p.k).toFixed(2)}`;
    this.model.setAttribute("viewBox", vb);
    this.ground.setAttribute("viewBox", vb);
    // The grid's fade follows the drawing.
    this.ground.style.setProperty("--gx", p.gx.toFixed(1) + "%");
    this.ground.style.setProperty("--gy", p.gy.toFixed(1) + "%");
  }

  /**
   * The viewBox that fits a machine's corners at scroll progress e. A machine
   * may also name points it reaches past them (m.reach), kept clear of
   * hero.avoid without counting toward its size.
   */
  place(m, e) {
    const cam = this.cam, { hero, play } = this.fr, W = this.W, H = this.H;
    const pts = m.box.map((p) => cam.project(...p));
    const b = boundsOf(pts), outline = m.reach ? hull(m.reach.map((p) => cam.project(...p))) : hull(pts);
    const a = e < 1 ? placeBox(b, outline, hero.region, hero.avoid) : null;
    const c = e > 0 ? placeBox(b, outline, play.region, null) : null;
    const mix = (key) => (a && c ? a[key] + (c[key] - a[key]) * e : (a || c)[key]);
    const k = mix("k"), x = mix("x"), y = mix("y");
    const vx = b.x0 - x / k, vy = b.y0 - y / k;
    return {
      k, vx, vy, cx: vx + W / 2 / k, cy: vy + H / 2 / k,
      gx: (x + b.w * k / 2) / W * 100, gy: (y + b.h * k * 0.6) / H * 100,
    };
  }

  // Ground grid, 1u, with every 4th line stronger. Far past the keyboard:
  // the CSS mask fades it out.
  layoutGround() {
    const cam = this.cam, G = 26;
    let minor = "", major = "";
    for (let i = Math.floor(X0 - G); i <= Math.ceil(X1 + G); i++) {
      const seg = lineOf(cam.project(i, Y0 - G, 0), cam.project(i, Y1 + G, 0));
      if (i % 4 === 0) major += seg; else minor += seg;
    }
    for (let j = Math.floor(Y0 - G); j <= Math.ceil(Y1 + G); j++) {
      const seg = lineOf(cam.project(X0 - G, j, 0), cam.project(X1 + G, j, 0));
      if (j % 4 === 0) major += seg; else minor += seg;
    }
    this.gGrid.setAttribute("d", minor);
    this.gGridMajor.setAttribute("d", major);
  }

  drawRipples(now) {
    const cam = this.cam, life = 1150;
    this.ripples = this.ripples.filter((r) => now - r.t < life);
    while (this.ripplePool.length < this.ripples.length) this.ripplePool.push(el("path", { class: "ripple" }, this.gRipples));
    this.ripplePool.forEach((p, i) => {
      const r = this.ripples[i];
      if (!r) { if (p.getAttribute("d")) p.setAttribute("d", ""); return; }
      const a = (now - r.t) / life;
      const radius = 0.5 + (1 - Math.pow(1 - a, 2.2)) * 9.5;
      p.setAttribute("d", pathOf(projectRing(cam, circle(r.x, r.y, radius, 64), 0)));
      p.style.opacity = ((1 - a) * (1 - a) * (r.ghost ? 0.6 : 1)).toFixed(3);
    });
  }
}

/**
 * The keyboard itself: case, keys and its ground furniture (construction
 * lines, hatched shadow, dimension). A machine for Keyboard3D, which calls
 * layout() when the camera moves and drawKey() when a key moves.
 */
class KeyboardModel {
  constructor(host) {
    this.host = host;
    this.name = "keyboard";
    this.box = BOX;
    this.keys = KEYS.map((k) => ({ ...k, p: 0, v: 0, target: 0, held: false, lit: 0 }));
    this.byCode = new Map(this.keys.map((k) => [k.code, k]));
    this.build();
    // Measure again once the legend font has loaded (it loads on first use).
    this.fitLegends();
    document.fonts?.ready.then(() => this.fitLegends());
    document.fonts?.addEventListener?.("loadingdone", () => this.fitLegends());
  }

  // A corner word wider than its cap ("control" on a 1u key) is set a little
  // smaller, so it stays on the cap's top face at every angle. Measured on a
  // hidden copy at a normal size: text this small measures with rounding.
  fitLegends() {
    if (!this._probe) this._probe = el("text", { class: "lg w-word", "font-size": 10 }, el("g", { class: "key", visibility: "hidden" }, this.host.model));
    for (const k of this.keys) {
      if (k.style !== "w") continue;
      this._probe.textContent = k.legend;
      const natural = this._probe.getComputedTextLength() / 10 * WORD;
      const room = k.w - GAP - 2 * TAPER - WORD_PAD - 0.04;
      const fit = natural > room ? +(WORD * room / natural).toFixed(3) : WORD;
      if (natural > 0 && fit !== (k.wordSize || WORD)) { k.wordSize = fit; k.changed = true; }
    }
    this.host.invalidate();
  }

  build() {
    const gg = this.gGround = el("g", { class: "m-keyboard" }, this.host.groundSlot);
    this.gGuides = el("path", { class: "guide" }, gg);
    this.gShadow = el("path", { class: "shadow", fill: "url(#kb-hatch)" }, gg);
    this.gDim = el("g", { class: "dim" }, gg);
    this.gDimLine = el("path", {}, this.gDim);
    this.gDimText = el("text", { "text-anchor": "middle" }, this.gDim);
    this.gDimText.textContent = "14.5u  ·  276 mm";

    const gm = this.gModel = el("g", { class: "m-keyboard" }, this.host.model);
    const kase = el("g", { class: "case" }, gm);
    this.cBody = el("path", { class: "body" }, kase);
    this.cTop = el("path", { class: "top" }, kase);
    this.cRidge = el("path", { class: "ridge" }, kase);
    this.cWell = el("path", { class: "well" }, kase);
    this.cBadge = el("text", { class: "badge" }, kase);
    this.cBadge.textContent = "clacktile";
    this.cSpec = el("text", { class: "spec", "text-anchor": "end" }, kase);
    this.cSpec.textContent = "ANSI · 78 keys · 1u = 19.05 mm";
    this.cLed = el("path", { class: "led" }, kase);

    // Keys are clipped to the space above the well, so a key sinking below
    // the plate disappears behind the case rim instead of painting over it.
    const mdefs = el("defs", {}, gm);
    const clip = el("clipPath", { id: "kb-well-clip", clipPathUnits: "userSpaceOnUse" }, mdefs);
    this.clipPath = el("path", {}, clip);
    this.gKeys = el("g", { class: "keys", "clip-path": "url(#kb-well-clip)" }, gm);
    for (const k of this.keys) {
      const g = el("g", { class: "key", "data-code": k.code });
      k.el = g;
      k.body = el("path", { class: "body" }, g);
      k.top = el("path", { class: "top" }, g);
      k.ridge = el("path", { class: "ridge" }, g);
      k.dish = el("path", { class: "dish" }, g);
      k.texts = [];
      const add = (txt, cls) => { const t = el("text", { class: "lg " + cls }, g); t.textContent = txt; k.texts.push(t); return t; };
      if (k.code === "Power") {
        k.ring = el("path", { class: "ring" }, g);
      } else if (k.style === "s") {
        const [a, b] = k.legend.split("\n");
        add(a, "s-top"); add(b, "s-bot");
      } else if (k.style === "w") {
        if (GLYPH[k.code]) add(GLYPH[k.code], "w-glyph");
        add(k.legend, "w-word");
      } else if (k.legend) {
        add(k.legend, k.style === "f" ? "f" : "c");
      }
      this.gKeys.appendChild(g);
    }
  }

  setColor(c) { this.cLed.style.setProperty("--led", c); }
  setLed(v) { this.cLed.style.opacity = (0.25 + v * 0.75).toFixed(3); }

  // Everything that changes only with the camera.
  layout(cam) {
    this.cam = cam;
    const x0 = X0, x1 = X1, y0 = Y0, y1 = Y1;
    // Seen from behind, printed text is turned round so it never reads
    // upside down. The plane's own axes keep it from ever reading mirrored.
    const flip = cam.ct < 0;
    this.flip = flip;

    // Construction lines: the case's edges, extended.
    const L = 40;
    this.gGuides.setAttribute("d",
      lineOf(cam.project(x0 - L, y1 + 0.9, 0), cam.project(x1 + L, y1 + 0.9, 0)) +
      lineOf(cam.project(x0 - 1.1, y0 - L, 0), cam.project(x0 - 1.1, y1 + L, 0)) +
      lineOf(cam.project(x0 - L, y0 - 1.4, 0), cam.project(x1 + L, y0 - 1.4, 0)));

    // Hatched shadow toward the front right.
    const foot = roundRect(x0, y0, x1, y1, 0.55);
    const shadowPts = projectRing(cam, foot, 0).concat(projectRing(cam, foot.map(([x, y]) => [x + 0.7, y + 1.1]), 0));
    this.gShadow.setAttribute("d", pathOf(hull(shadowPts)));

    // Dimension line along the front edge.
    const dy = y1 + 0.9;
    const a = cam.project(0, dy, 0), c = cam.project(WIDTH, dy, 0);
    const tick = (x) => lineOf(cam.project(x, dy - 0.28, 0), cam.project(x, dy + 0.28, 0));
    this.gDimLine.setAttribute("d", lineOf(a, c) + tick(0) + tick(WIDTH));
    this.gDimText.setAttribute("transform", matrixOf(cam.planeMatrix(WIDTH / 2, dy + 0.55 - (flip ? 0.34 * CAP : 0), 0), flip));
    setOnce(this.gDimText, "font-size", "0.34");

    // Case.
    const kb = block(cam, { x0, y0, x1, y1, z0: 0, h: CASE_H, r: 0.55, dish: 0 });
    this.cBody.setAttribute("d", kb.body);
    this.cTop.setAttribute("d", kb.top);
    this.cRidge.setAttribute("d", kb.ridge);
    const well = roundRect(-0.14, -0.14, WIDTH + 0.14, DEPTH + 0.14, 0.18);
    this.cWell.setAttribute("d", pathOf(projectRing(cam, well, CASE_H)));
    this.clipPath.setAttribute("d", pathOf(hull(projectRing(cam, well, CASE_H).concat(projectRing(cam, well, CASE_H + CAP_H + 0.4)))));
    // Case labels turn round in place: same strip of the rim, read from behind.
    const flat = (node, x, y, size, anchor) => {
      node.setAttribute("transform", matrixOf(cam.planeMatrix(x, flip ? y - size * CAP : y, CASE_H), flip));
      setOnce(node, "font-size", size);
      setOnce(node, "text-anchor", flip ? (anchor === "start" ? "end" : "start") : anchor);
    };
    flat(this.cBadge, 0.02, -0.38, 0.3, "start");
    flat(this.cSpec, WIDTH, -0.38, 0.2, "end");
    this.cLed.setAttribute("d", pathOf(projectRing(cam, roundRect(1.78, -0.56, 2.12, -0.44, 0.05), CASE_H)));

    // Paint order changes only with the camera.
    this.sortKeys();
  }

  drawKey(k) {
    const cam = this.cam;
    const z0 = CASE_H - Math.max(-0.3, k.p) * TRAVEL;
    const g = GAP / 2;
    const x0 = k.x + g, y0 = k.y + g, x1 = k.x + k.w - g, y1 = k.y + k.d - g;
    const shape = block(cam, { x0, y0, x1, y1, z0, h: CAP_H, r: 0.1, rTop: 0.08, taper: TAPER, dish: k.code === "Power" ? 0 : 0.07 });
    k.body.setAttribute("d", shape.body);
    k.top.setAttribute("d", shape.top);
    k.ridge.setAttribute("d", shape.ridge);
    k.dish.setAttribute("d", shape.dish);
    const zt = z0 + CAP_H;
    const tx0 = x0 + TAPER, ty0 = y0 + TAPER, tx1 = x1 - TAPER, ty1 = y1 - TAPER;
    const tw = tx1 - tx0, td = ty1 - ty0;
    if (k.ring) {
      k.ring.setAttribute("d", pathOf(projectRing(cam, circle(tx0 + tw / 2, ty0 + td / 2, Math.min(tw, td) * 0.32, 32), zt)));
      return;
    }
    // Seen from behind, the whole legend turns round the middle of the cap.
    // Arrows stay put: they point along the keyboard, not at the reader.
    const flip = this.flip && !ARROWS.has(k.code), cx = tx0 + tw / 2, cy = ty0 + td / 2;
    const place = (t, x, y, size, anchor = "middle") => {
      if (flip) { x = 2 * cx - x; y = 2 * cy - y; }
      t.setAttribute("transform", matrixOf(cam.planeMatrix(x, y, zt), flip));
      setOnce(t, "font-size", size);
      setOnce(t, "text-anchor", anchor);
    };
    const right = k.x + k.w / 2 > WIDTH / 2;
    if (k.style === "s") {
      place(k.texts[0], tx0 + tw / 2, ty0 + td * 0.4, 0.2);
      place(k.texts[1], tx0 + tw / 2, ty0 + td * 0.8, 0.2);
    } else if (k.style === "w") {
      const pad = WORD_PAD;
      const ax = right ? tx1 - pad : tx0 + pad, anchor = right ? "end" : "start";
      let i = 0;
      if (GLYPH[k.code]) place(k.texts[i++], ax, ty0 + td * 0.38, 0.2, anchor);
      place(k.texts[i], ax, ty1 - pad, k.wordSize || WORD, anchor);
    } else if (k.texts.length) {
      const fn = k.style === "f";
      const half = k.d < 0.9 && !fn;
      place(k.texts[0], tx0 + tw / 2, ty0 + td / 2 + (fn ? 0.05 : half ? 0.06 : 0.1), fn ? 0.17 : half ? 0.16 : 0.28);
    }
  }

  sortKeys() {
    const cam = this.cam, keys = this.keys, n = keys.length;
    // Screen boxes at rest height are close enough to find who can overlap.
    const box = keys.map((k) => bounds(cam, [[k.x, k.y, CASE_H], [k.x + k.w, k.y, CASE_H], [k.x, k.y + k.d, CASE_H], [k.x + k.w, k.y + k.d, CASE_H],
      [k.x, k.y, CASE_H + CAP_H], [k.x + k.w, k.y, CASE_H + CAP_H], [k.x, k.y + k.d, CASE_H + CAP_H], [k.x + k.w, k.y + k.d, CASE_H + CAP_H]]));
    const after = keys.map(() => []), indeg = new Array(n).fill(0);
    for (let i = 0; i < n; i++) {
      for (let j = i + 1; j < n; j++) {
        const a = box[i], b = box[j];
        if (a.x1 <= b.x0 || b.x1 <= a.x0 || a.y1 <= b.y0 || b.y1 <= a.y0) continue;
        const A = keys[i], B = keys[j];
        // Two keys never overlap in plan, so a vertical plane separates them;
        // the one on the camera's side of it is nearer and paints later.
        let farI;
        if (A.x + A.w <= B.x + 1e-6 || B.x + B.w <= A.x + 1e-6) farI = (A.x + A.w / 2) * cam.st < (B.x + B.w / 2) * cam.st;
        else farI = (A.y + A.d / 2) * cam.ct < (B.y + B.d / 2) * cam.ct;
        if (farI) { after[i].push(j); indeg[j]++; } else { after[j].push(i); indeg[i]++; }
      }
    }
    const depth = keys.map((k) => cam.depth(k.x + k.w / 2, k.y + k.d / 2, CASE_H));
    const done = new Array(n).fill(false), order = [];
    for (let c = 0; c < n; c++) {
      let pick = -1;
      for (let i = 0; i < n; i++) if (!done[i] && indeg[i] === 0 && (pick < 0 || depth[i] < depth[pick])) pick = i;
      if (pick < 0) { // a cycle (cannot happen for disjoint boxes, but never hang): farthest first
        for (let i = 0; i < n; i++) if (!done[i] && (pick < 0 || depth[i] < depth[pick])) pick = i;
      }
      done[pick] = true;
      order.push(pick);
      for (const j of after[pick]) indeg[j]--;
    }
    const sig = order.join(",");
    if (sig === this._order) return;
    this._order = sig;
    // Move only the keys that are out of place: a turn changes a few at a time.
    let ref = this.gKeys.firstChild;
    for (const i of order) {
      const n = keys[i].el;
      if (n === ref) ref = ref.nextSibling;
      else this.gKeys.insertBefore(n, ref);
    }
  }
}

/**
 * Draws a machine at its own framing P inside a viewBox set for framing V
 * (both {k, vx, vy}), or, with no P, at the viewBox's own.
 */
function pin(m, P, V) {
  const r = P ? P.k / V.k : 1;
  const t = P ? `matrix(${r.toFixed(5)} 0 0 ${r.toFixed(5)} ${(V.vx - r * P.vx).toFixed(3)} ${(V.vy - r * P.vy).toFixed(3)})` : null;
  for (const g of [m.gGround, m.gModel]) { if (t) g.setAttribute("transform", t); else g.removeAttribute("transform"); }
  m.pinned = !!P;
}

/** Scroll progress, eased in and out so the turn starts and lands softly. */
function ease(p) { return p * p * (3 - 2 * p); }

function boundsOf(pts) {
  let x0 = Infinity, y0 = Infinity, x1 = -Infinity, y1 = -Infinity;
  for (const [x, y] of pts) {
    if (x < x0) x0 = x; if (x > x1) x1 = x;
    if (y < y0) y0 = y; if (y > y1) y1 = y;
  }
  return { x0, y0, x1, y1, w: x1 - x0, h: y1 - y0 };
}

/**
 * Fits drawing bounds b into a region of the stage: as large as fits,
 * centred. If that covers any rect in `keep`, it shrinks about the region's
 * centre until it clears them all, found by bisection so the size changes
 * smoothly with the angle. Returns {k, x, y}: scale and top-left corner in
 * stage px.
 */
function placeBox(b, outline, reg, keep) {
  const kMax = Math.min(reg.w / b.w, reg.h / b.h);
  const at = (k) => ({ k, x: reg.x + (reg.w - b.w * k) / 2, y: reg.y + (reg.h - b.h * k) / 2 });
  const hits = (p) => {
    const poly = outline.map(([sx, sy]) => [(sx - b.x0) * p.k + p.x, (sy - b.y0) * p.k + p.y]);
    return keep.some((r) => polyHitsRect(poly, r));
  };
  if (!keep || !keep.length || !hits(at(kMax))) return at(kMax);
  let lo = kMax * 0.3, hi = kMax;
  for (let i = 0; i < 16; i++) {
    const m = (lo + hi) / 2;
    if (hits(at(m))) hi = m; else lo = m;
  }
  return at(lo);
}

/**
 * Screen size of the whole keyboard at an angle, in drawing units: for laying
 * a page out around it. With dims, it also takes in the dimension line and its
 * label on the ground in front; with guide, the construction line behind it.
 */
export function outlineAt(yaw, pitch, dims = false, guide = false) {
  let pts = BOX;
  if (dims) pts = pts.concat([[0, Y1 + 1.5, 0], [WIDTH, Y1 + 1.5, 0]]);
  if (guide) pts = pts.concat([[0, Y0 - 1.4, 0], [WIDTH, Y0 - 1.4, 0]]);
  return bounds(new Camera({ yaw, pitch, scale: SCALE }), pts);
}

/** Does a convex polygon (screen px) overlap an axis-aligned rect {x, y, w, h}? */
function polyHitsRect(poly, r) {
  const inRect = ([x, y]) => x >= r.x && x <= r.x + r.w && y >= r.y && y <= r.y + r.h;
  if (poly.some(inRect)) return true;
  const rc = [[r.x, r.y], [r.x + r.w, r.y], [r.x + r.w, r.y + r.h], [r.x, r.y + r.h]];
  const inPoly = ([x, y]) => {
    let sign = 0;
    for (let i = 0; i < poly.length; i++) {
      const [ax, ay] = poly[i], [bx, by] = poly[(i + 1) % poly.length];
      const c = (bx - ax) * (y - ay) - (by - ay) * (x - ax);
      if (c !== 0) { if (sign && Math.sign(c) !== sign) return false; sign = Math.sign(c); }
    }
    return true;
  };
  if (rc.some(inPoly)) return true;
  const cross = (o, a, b) => (a[0] - o[0]) * (b[1] - o[1]) - (a[1] - o[1]) * (b[0] - o[0]);
  const segs = (p, q, a, b) => cross(p, q, a) * cross(p, q, b) < 0 && cross(a, b, p) * cross(a, b, q) < 0;
  for (let i = 0; i < poly.length; i++) {
    const p = poly[i], q = poly[(i + 1) % poly.length];
    for (let j = 0; j < 4; j++) if (segs(p, q, rc[j], rc[(j + 1) % 4])) return true;
  }
  return false;
}

// Clacktile homepage: the typing demo. Plays the app's own samples with the
// app's voicing rules (AudioEngine.trigger): stereo pan by key position,
// triangular pitch jitter up to +/-4% x 0.5, uniform level jitter up to
// +/-2.5 dB x 0.5, a different variant than last time, and key-up sounds.
(() => {
  "use strict";

  const SOUND_ROOT = "assets/sounds/";
  const STEREO_WIDTH = 0.5, PITCH_VARIATION = 0.5, VOLUME_VARIATION = 0.5;

  // ---------- Keyboard geometry (ANSI MacBook, 14.5u wide, as KeyLayout.swift) ----------
  // [code, legend, width(u), class]
  const S = "standard", M = "modifier", B = "backspace", E = "enter", SP = "space";
  const ROWS = [
    [["Backquote", "`"], ["Digit1", "1"], ["Digit2", "2"], ["Digit3", "3"], ["Digit4", "4"], ["Digit5", "5"], ["Digit6", "6"], ["Digit7", "7"], ["Digit8", "8"], ["Digit9", "9"], ["Digit0", "0"], ["Minus", "-"], ["Equal", "="], ["Backspace", "delete", 1.5, B]],
    [["Tab", "tab", 1.5, M], ["KeyQ", "Q"], ["KeyW", "W"], ["KeyE", "E"], ["KeyR", "R"], ["KeyT", "T"], ["KeyY", "Y"], ["KeyU", "U"], ["KeyI", "I"], ["KeyO", "O"], ["KeyP", "P"], ["BracketLeft", "["], ["BracketRight", "]"], ["Backslash", "\\"]],
    [["CapsLock", "caps", 1.75, M], ["KeyA", "A"], ["KeyS", "S"], ["KeyD", "D"], ["KeyF", "F"], ["KeyG", "G"], ["KeyH", "H"], ["KeyJ", "J"], ["KeyK", "K"], ["KeyL", "L"], ["Semicolon", ";"], ["Quote", "'"], ["Enter", "return", 1.75, E]],
    [["ShiftLeft", "shift", 2.25, M], ["KeyZ", "Z"], ["KeyX", "X"], ["KeyC", "C"], ["KeyV", "V"], ["KeyB", "B"], ["KeyN", "N"], ["KeyM", "M"], ["Comma", ","], ["Period", "."], ["Slash", "/"], ["ShiftRight", "shift", 2.25, M]],
    [["Fn", "fn", 1, M], ["ControlLeft", "ctrl", 1, M], ["AltLeft", "opt", 1, M], ["MetaLeft", "cmd", 1.25, M], ["Space", "", 5, SP], ["MetaRight", "cmd", 1.25, M], ["AltRight", "opt", 1, M], ["ArrowLeft", "◀"], ["@stack", null, 1], ["ArrowRight", "▶"]],
  ];
  const KEYS = new Map(); // code -> {cls, x}
  const BLOCK = 14.5;
  ROWS.forEach((row) => {
    let u = 0;
    for (const [code, , w = 1, cls = S] of row) {
      if (code === "@stack") {
        KEYS.set("ArrowUp", { cls: S, x: (u + 0.5) / BLOCK });
        KEYS.set("ArrowDown", { cls: S, x: (u + 0.5) / BLOCK });
      } else {
        KEYS.set(code, { cls, x: Math.min(1, (u + w / 2) / BLOCK) });
      }
      u += w;
    }
  });
  // Keys not drawn: function row, navigation and keypad.
  KEYS.set("Escape", { cls: M, x: 0.75 / BLOCK });
  for (let i = 1; i <= 12; i++) KEYS.set("F" + i, { cls: S, x: (i + 1) / BLOCK });
  KEYS.set("Delete", { cls: B, x: 1 });
  KEYS.set("NumpadEnter", { cls: E, x: 1 });
  KEYS.set("IntlBackslash", { cls: S, x: 0.5 / BLOCK });
  KEYS.set("ContextMenu", { cls: M, x: 0.9 });
  const keyInfo = (code) => KEYS.get(code) || (code.startsWith("Numpad") ? { cls: S, x: 1 } : null);

  // Soft keyboards (iOS/Android) often give an empty `code`: derive it from the character.
  function codeFromKey(key) {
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

  // ---------- Audio ----------
  const AC = window.AudioContext || window.webkitAudioContext;
  const OAC = window.OfflineAudioContext || window.webkitOfflineAudioContext;
  const stats = { decoded: 0, failed: 0, started: 0, previews: 0, errors: [] };
  let ctx = null, master = null, out = null, decoder = null;
  let manifest = null, manifestPromise = null;
  let current = "creamy";
  let volume = 0.55;
  const opts = { spatial: true, keyup: true, pitch: true };
  const presetCache = new Map(); // id -> Promise<preset {slots: {cls: {down:[buf], up:[buf]}}}>
  const lastVariant = new Map();

  function gainFor(v) { return v * v * 1.1; } // perceptual curve, like the app's volume slider

  function ensureContext() {
    if (!AC) return null;
    if (!ctx) {
      try { ctx = new AC({ latencyHint: "interactive" }); } catch (_) { ctx = new AC(); }
      master = ctx.createGain();
      master.gain.value = gainFor(volume);
      // Transparent below about -6 dBFS, smooth saturation above, like the app's limiter.
      out = ctx.createWaveShaper();
      const n = 2048, curve = new Float32Array(n);
      for (let i = 0; i < n; i++) {
        const x = (i / (n - 1)) * 4 - 2, a = Math.abs(x);
        curve[i] = a <= 0.5 ? x : Math.sign(x) * (0.5 + 0.5 * Math.tanh((a - 0.5) / 0.5));
      }
      out.curve = curve;
      master.connect(out).connect(ctx.destination);
    }
    if (ctx.state !== "running") ctx.resume().catch(() => {});
    return ctx;
  }

  function getDecoder() {
    // Decoding does not need a running (gesture-unlocked) context.
    if (!decoder) decoder = ctx || (OAC ? new OAC(1, 1, 48000) : null);
    return decoder;
  }

  function decode(arrayBuffer) {
    const d = getDecoder();
    return new Promise((resolve, reject) => {
      const p = d.decodeAudioData(arrayBuffer, resolve, reject); // callback form for older Safari
      if (p && p.catch) p.catch(reject);
    });
  }

  // MP3 encoders put ~25 ms of silence in front; the samples themselves start at
  // the attack, so skip to the first audible sample to keep latency low.
  function leadIn(buf) {
    const d = buf.getChannelData(0);
    let peak = 0;
    for (let i = 0; i < d.length; i++) { const a = Math.abs(d[i]); if (a > peak) peak = a; }
    const th = Math.max(0.002, peak * 0.02);
    for (let i = 0; i < d.length; i++) {
      if (Math.abs(d[i]) > th) return Math.max(0, i - 16) / buf.sampleRate;
    }
    return 0;
  }

  async function loadBuffer(path) {
    const r = await fetch(SOUND_ROOT + path);
    if (!r.ok) throw new Error(path + ": HTTP " + r.status);
    const buf = await decode(await r.arrayBuffer());
    stats.decoded++;
    return { buf, lead: leadIn(buf) };
  }

  function loadManifest() {
    if (!manifestPromise) {
      manifestPromise = fetch(SOUND_ROOT + "manifest.json")
        .then((r) => { if (!r.ok) throw new Error("manifest: HTTP " + r.status); return r.json(); })
        .then((m) => { manifest = m; return m; });
    }
    return manifestPromise;
  }

  function loadPreset(id) {
    if (!presetCache.has(id)) {
      const p = loadManifest().then(async (m) => {
        const def = m.presets.find((x) => x.id === id);
        if (!def) throw new Error("unknown preset " + id);
        const slots = {};
        const jobs = [];
        for (const [cls, dirs] of Object.entries(def.slots)) {
          slots[cls] = {};
          for (const [dir, files] of Object.entries(dirs)) {
            const arr = (slots[cls][dir] = []);
            files.forEach((f, i) => jobs.push(loadBuffer(f).then((b) => { arr[i] = b; })));
          }
        }
        const results = await Promise.allSettled(jobs);
        results.forEach((r) => { if (r.status === "rejected") { stats.failed++; stats.errors.push(String(r.reason)); } });
        for (const cls in slots) for (const dir in slots[cls]) slots[cls][dir] = slots[cls][dir].filter(Boolean);
        return { id, def, slots };
      });
      p.catch(() => presetCache.delete(id));
      presetCache.set(id, p);
    }
    return presetCache.get(id);
  }

  let ready = null; // the loaded preset object for `current`

  function pickVariant(key, n) {
    if (n <= 1) return 0;
    const last = lastVariant.get(key);
    let v;
    if (last !== undefined && last < n) { v = Math.floor(Math.random() * (n - 1)); if (v >= last) v++; }
    else v = Math.floor(Math.random() * n);
    lastVariant.set(key, v);
    return v;
  }

  function trigger(preset, cls, dir, x) {
    if (!ctx || !preset) return false;
    if (dir === "up" && !opts.keyup) return false;
    let list = preset.slots[cls] && preset.slots[cls][dir];
    if ((!list || !list.length) && dir === "down") { cls = S; list = preset.slots[S] && preset.slots[S].down; }
    if (!list || !list.length) return false;
    const s = list[pickVariant(preset.id + cls + dir, list.length)];

    const src = ctx.createBufferSource();
    src.buffer = s.buf;
    if (opts.pitch) {
      const tri = Math.random() + Math.random() - 1;
      src.playbackRate.value = 1 + tri * 0.04 * PITCH_VARIATION;
    }
    const db = (Math.random() * 2 - 1) * 2.5 * VOLUME_VARIATION;
    const g = ctx.createGain();
    g.gain.value = Math.pow(10, db / 20);
    let node = src.connect(g);
    const pan = opts.spatial ? (x * 2 - 1) * STEREO_WIDTH : 0;
    if (ctx.createStereoPanner) {
      const p = ctx.createStereoPanner();
      p.pan.value = pan; // equal-power for a mono source, as the app's mixer
      node = node.connect(p);
    }
    node.connect(master);
    src.start(0, s.lead);
    stats.started++;
    return true;
  }

  // ---------- Selection ----------
  const $ = (sel, root = document) => root.querySelector(sel);
  const $$ = (sel, root = document) => Array.from(root.querySelectorAll(sel));
  const cards = $$(".sound");
  const pad = $(".pad");
  const typebox = $("#typebox");
  const kb = $("[data-kb]");
  const panDot = $("[data-pan]");
  const status = $("[data-pad-status]");

  function cardColor(id) {
    const c = cards.find((el) => el.dataset.id === id);
    return c ? getComputedStyle(c).getPropertyValue("--sw").trim() : "";
  }

  function select(id, { audition = false } = {}) {
    current = id;
    cards.forEach((c) => $(".pick", c).setAttribute("aria-checked", String(c.dataset.id === id)));
    $$("[data-menu-id]").forEach((el) => el.classList.toggle("on", el.dataset.menuId === id));
    const card = cards.find((c) => c.dataset.id === id);
    const name = card ? $(".s-name", card).firstChild.textContent.trim() : id;
    $$("[data-menu-name]").forEach((el) => (el.textContent = name));
    if (kb) kb.style.setProperty("--sw", cardColor(id));
    ready = null;
    loadPreset(id).then((p) => {
      if (current !== id) return;
      ready = p;
      if (audition) playAudition(p);
    }).catch((e) => stats.errors.push(String(e)));
  }

  // Three quick keystrokes when a sound is picked, like the app's menu.
  function playAudition(p) {
    if (!ensureContext()) return;
    const seq = [["KeyF", 0], ["KeyJ", 0.11], ["Space", 0.24]];
    seq.forEach(([code, t]) => {
      const k = keyInfo(code);
      setTimeout(() => { trigger(p, k.cls, "down", k.x); flashKey(code, true); }, t * 1000);
      setTimeout(() => { trigger(p, k.cls, "up", k.x); flashKey(code, false); }, t * 1000 + 85);
    });
  }

  cards.forEach((card) => {
    const id = card.dataset.id;
    $(".pick", card).addEventListener("click", () => { ensureContext(); select(id, { audition: true }); });
    // Warm the cache before the click lands.
    const warm = () => loadPreset(id).catch(() => {});
    card.addEventListener("pointerenter", warm, { passive: true });
    card.addEventListener("focusin", warm);
    $(".play", card).addEventListener("click", (e) => togglePreview(id, e.currentTarget));
  });

  // Arrow keys move between the radio cards.
  $(".sounds").addEventListener("keydown", (e) => {
    if (!e.target.classList.contains("pick")) return;
    const i = cards.findIndex((c) => c.contains(e.target));
    let j = -1;
    if (e.key === "ArrowRight" || e.key === "ArrowDown") j = (i + 1) % cards.length;
    if (e.key === "ArrowLeft" || e.key === "ArrowUp") j = (i - 1 + cards.length) % cards.length;
    if (j < 0) return;
    e.preventDefault();
    const btn = $(".pick", cards[j]);
    btn.focus();
    btn.click();
  });
  // Roving tabindex for the radio group.
  function syncTabIndex() {
    cards.forEach((c) => { const b = $(".pick", c); b.tabIndex = b.getAttribute("aria-checked") === "true" ? 0 : -1; });
  }
  new MutationObserver(syncTabIndex).observe($(".sounds"), { subtree: true, attributes: true, attributeFilter: ["aria-checked"] });
  syncTabIndex();

  // ---------- Preview clips ----------
  const previewCache = new Map();
  let playing = null; // {src, btn}

  function stopPreview() {
    if (!playing) return;
    try { playing.src.onended = null; playing.src.stop(); } catch (_) {}
    playing.btn.setAttribute("aria-pressed", "false");
    playing = null;
  }

  async function togglePreview(id, btn) {
    const wasThis = playing && playing.btn === btn;
    stopPreview();
    if (wasThis || !ensureContext()) return;
    btn.setAttribute("aria-pressed", "true");
    const token = {};
    playing = { src: { stop() {} }, btn, token };
    try {
      if (!previewCache.has(id)) {
        const m = await loadManifest();
        const def = m.presets.find((x) => x.id === id);
        previewCache.set(id, loadBuffer(def.preview));
      }
      const { buf } = await previewCache.get(id);
      if (!playing || playing.token !== token) return;
      const src = ctx.createBufferSource();
      src.buffer = buf;
      src.connect(master);
      src.onended = () => { if (playing && playing.src === src) stopPreview(); };
      src.start();
      stats.previews++;
      playing.src = src;
    } catch (e) {
      previewCache.delete(id);
      stats.errors.push(String(e));
      if (playing && playing.token === token) stopPreview();
    }
  }

  // ---------- Visual keyboard ----------
  const keyEls = new Map();
  if (kb) {
    for (const row of ROWS) {
      const r = document.createElement("div");
      r.className = "kb-row";
      for (const [code, legend, w = 1] of row) {
        if (code === "@stack") {
          const st = document.createElement("div");
          st.className = "k-stack";
          for (const [c, l] of [["ArrowUp", "▲"], ["ArrowDown", "▼"]]) {
            const k = document.createElement("span");
            k.className = "k half";
            k.textContent = l;
            st.appendChild(k);
            keyEls.set(c, k);
          }
          r.appendChild(st);
          continue;
        }
        const k = document.createElement("span");
        k.className = "k";
        k.style.setProperty("--w", w);
        k.textContent = legend;
        r.appendChild(k);
        keyEls.set(code, k);
      }
      kb.appendChild(r);
    }
  }
  function flashKey(code, down) {
    const el = keyEls.get(code) || (code === "ShiftRight" ? null : keyEls.get(code.replace("Right", "Left")));
    if (el) el.classList.toggle("down", down);
  }

  // ---------- Typing ----------
  const held = new Set();
  let lastKeyEventAt = 0;

  function press(code, dir) {
    const k = keyInfo(code);
    if (!k) return;
    flashKey(code, dir === "down");
    if (dir === "down" && panDot) panDot.style.left = (opts.spatial ? 50 + (k.x * 2 - 1) * STEREO_WIDTH * 100 : 50) + "%";
    if (!ensureContext()) return;
    if (ready) { trigger(ready, k.cls, dir, k.x); return; }
    // First keystroke while the sound is still decoding: play it if it is ready soon.
    const t0 = performance.now(), id = current;
    loadPreset(id).then((p) => { if (current === id && performance.now() - t0 < 150) trigger(p, k.cls, dir, k.x); }).catch(() => {});
  }

  typebox.addEventListener("keydown", (e) => {
    const code = e.code || codeFromKey(e.key);
    if (!code || e.isComposing) return;
    lastKeyEventAt = performance.now();
    if (e.repeat || held.has(code)) return; // the app ignores auto-repeat by default
    held.add(code);
    press(code, "down");
  });
  // Key-ups are caught on the window, so a key released after Tab moved focus still sounds.
  window.addEventListener("keyup", (e) => {
    const code = e.code || codeFromKey(e.key);
    if (!held.has(code)) return;
    held.delete(code);
    press(code, "up");
    // macOS swallows other key-ups while Command is held.
    if (code.startsWith("Meta")) { for (const c of held) flashKey(c, false); held.clear(); }
  });
  window.addEventListener("blur", () => { for (const c of held) flashKey(c, false); held.clear(); });

  // Soft keyboards that send no usable keydown: sound the text as it arrives.
  typebox.addEventListener("input", (e) => {
    if (performance.now() - lastKeyEventAt < 60) return;
    let code = "";
    if (e.inputType === "deleteContentBackward") code = "Backspace";
    else if (e.inputType === "insertLineBreak") code = "Enter";
    else if (e.data) code = codeFromKey(e.data.slice(-1));
    if (!code) return;
    press(code, "down");
    setTimeout(() => press(code, "up"), 80);
  });
  // Keep the box short.
  typebox.addEventListener("input", () => {
    if (typebox.value.length > 800) typebox.value = typebox.value.slice(-400);
  });

  typebox.addEventListener("pointerdown", () => ensureContext());
  typebox.addEventListener("focus", () => { pad.classList.add("live"); status.textContent = "Listening. Type away"; });
  typebox.addEventListener("blur", () => { pad.classList.remove("live"); status.textContent = "Click here and start typing"; });

  // ---------- Controls ----------
  const vol = $("[data-volume]");
  function setVolume(v) {
    volume = v;
    if (master) master.gain.setTargetAtTime(gainFor(v), ctx.currentTime, 0.015);
    const pct = Math.round(v * 100) + "%";
    const fill = $("[data-menu-vol]"), knob = $("[data-menu-knob]");
    if (fill) fill.style.width = pct;
    if (knob) knob.style.left = pct;
  }
  vol.addEventListener("input", () => setVolume(vol.value / 100));
  vol.addEventListener("change", () => {
    // Like the app: letting go of the slider plays one test keystroke.
    if (ready && ensureContext()) { const k = keyInfo("KeyG"); trigger(ready, k.cls, "down", k.x); setTimeout(() => trigger(ready, k.cls, "up", k.x), 85); }
  });
  $$("[data-opt]").forEach((cb) => cb.addEventListener("change", () => { opts[cb.dataset.opt] = cb.checked; }));
  setVolume(vol.value / 100);

  // ---------- Hero keycaps ----------
  $$(".cap-l").forEach((cap, i) => {
    const x = 0.12 + (i / 8) * 0.76;
    cap.addEventListener("pointerdown", () => {
      ensureContext();
      cap.classList.add("down");
      const fire = (p) => trigger(p, S, "down", x);
      if (ready) fire(ready); else loadPreset(current).then(fire).catch(() => {});
    });
    const up = () => {
      if (!cap.classList.contains("down")) return;
      cap.classList.remove("down");
      if (ready) trigger(ready, S, "up", x);
    };
    cap.addEventListener("pointerup", up);
    cap.addEventListener("pointerleave", up);
  });

  // ---------- Start ----------
  select(current);

  // Hook for automated checks (no effect on the page).
  window.__clacktile = {
    stats,
    get context() { return ctx; },
    get ready() { return !!ready; },
    get current() { return current; },
    mute() { ensureContext(); master.gain.cancelScheduledValues(0); master.gain.value = 0; volume = 0; },
    press,
    loadPreset,
  };
})();

// The site's sound engine. Plays the app's own samples with the app's voicing
// rules (AudioEngine.trigger): stereo pan by key position, triangular pitch
// jitter up to ±4% × 0.5, uniform level jitter up to ±2.5 dB × 0.5, a
// different variant than last time, and key-up sounds.

import { keyInfo, S } from "./layout.js";

const SOUND_ROOT = "assets/sounds/";
const STEREO_WIDTH = 0.5, PITCH_VARIATION = 0.5, VOLUME_VARIATION = 0.5;

const AC = window.AudioContext || window.webkitAudioContext;
const OAC = window.OfflineAudioContext || window.webkitOfflineAudioContext;

export const stats = { decoded: 0, failed: 0, started: 0, previews: 0, errors: [] };
export const opts = { spatial: true, keyup: true, pitch: true };

let ctx = null, master = null, decoder = null;
let manifestPromise = null;
let current = "creamy";
let volume = 0.6;
let ready = null; // loaded preset for `current`
const presetCache = new Map();
const lastVariant = new Map();
const listeners = new Set();

export const STEREO = STEREO_WIDTH;
export const getCurrent = () => current;
export const isReady = () => !!ready;
export const getContext = () => ctx;
export const getVolume = () => volume;

/** Called with ({type, ...}) on "select", "trigger", "preview". */
export function on(fn) { listeners.add(fn); return () => listeners.delete(fn); }
const emit = (e) => listeners.forEach((fn) => { try { fn(e); } catch (_) {} });

const gainFor = (v) => v * v * 1.1; // perceptual curve, like the app's volume slider

export function ensureContext() {
  if (!AC) return null;
  if (!ctx) {
    try { ctx = new AC({ latencyHint: "interactive" }); } catch (_) { ctx = new AC(); }
    master = ctx.createGain();
    master.gain.value = gainFor(volume);
    // Transparent below about -6 dBFS, smooth saturation above, like the app's limiter.
    const shaper = ctx.createWaveShaper();
    const n = 2048, curve = new Float32Array(n);
    for (let i = 0; i < n; i++) {
      const x = (i / (n - 1)) * 4 - 2, a = Math.abs(x);
      curve[i] = a <= 0.5 ? x : Math.sign(x) * (0.5 + 0.5 * Math.tanh((a - 0.5) / 0.5));
    }
    shaper.curve = curve;
    master.connect(shaper).connect(ctx.destination);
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

export async function loadBuffer(path) {
  // One retry: a dropped connection should not leave a key without a sound.
  const r = await fetch(SOUND_ROOT + path).catch(() => new Promise((ok) => setTimeout(ok, 300)).then(() => fetch(SOUND_ROOT + path)));
  if (!r.ok) throw new Error(path + ": HTTP " + r.status);
  const buf = await decode(await r.arrayBuffer());
  stats.decoded++;
  return { buf, lead: leadIn(buf) };
}

export function loadManifest() {
  if (!manifestPromise) {
    manifestPromise = fetch(SOUND_ROOT + "manifest.json")
      .then((r) => { if (!r.ok) throw new Error("manifest: HTTP " + r.status); return r.json(); });
    manifestPromise.catch(() => { manifestPromise = null; });
  }
  return manifestPromise;
}

export function loadPreset(id) {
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
      let missing = 0;
      results.forEach((r) => { if (r.status === "rejected") { missing++; stats.failed++; stats.errors.push(String(r.reason)); } });
      // Use what loaded now, but do not keep a partial set: the next
      // select() or keystroke fetches the missing samples again.
      if (missing) setTimeout(() => { if (presetCache.get(id) === p) presetCache.delete(id); }, 0);
      for (const cls in slots) for (const dir in slots[cls]) slots[cls][dir] = slots[cls][dir].filter(Boolean);
      return { id, def, slots, partial: missing > 0 };
    });
    p.catch(() => presetCache.delete(id));
    presetCache.set(id, p);
  }
  return presetCache.get(id);
}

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
  if (!ctx || !preset) return null;
  if (dir === "up" && !opts.keyup) return null;
  let list = preset.slots[cls] && preset.slots[cls][dir];
  if ((!list || !list.length) && dir === "down") { cls = S; list = preset.slots[S] && preset.slots[S].down; }
  if (!list || !list.length) return null;
  const vi = pickVariant(preset.id + cls + dir, list.length);
  const s = list[vi];

  const src = ctx.createBufferSource();
  src.buffer = s.buf;
  let rate = 1;
  if (opts.pitch) {
    const tri = Math.random() + Math.random() - 1;
    rate = 1 + tri * 0.04 * PITCH_VARIATION;
    src.playbackRate.value = rate;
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
  return { cls, dir, pan, variant: vi + 1, variants: list.length, rate, db };
}

/**
 * A key went down or up. Returns what the voice rules picked (for the
 * readout), or null when nothing played.
 */
let refreshing = 0;
// A preset that loaded with gaps is fetched again (at most every 2 s) and
// swapped in once it is whole, so a brief network drop does not leave keys
// silent for the rest of the visit.
function refreshPartial() {
  const now = performance.now();
  if (!ready || !ready.partial || now - refreshing < 2000) return;
  refreshing = now;
  const id = current;
  loadPreset(id).then((p) => { if (current === id && ready && ready.partial) ready = p; }).catch(() => {});
}

export function press(code, dir) {
  const k = keyInfo(code);
  if (!k) return null;
  if (dir === "cancel") return null; // a touch that turned into a scroll
  if (!ensureContext()) return null;
  refreshPartial();
  if (ready) {
    const v = trigger(ready, k.cls, dir, k.x);
    emit({ type: "trigger", code, dir, x: k.x, voice: v });
    return v;
  }
  // First keystroke while the sound is still decoding: play it if it is ready soon.
  const t0 = performance.now(), id = current;
  loadPreset(id).then((p) => {
    if (current === id && performance.now() - t0 < 150) {
      emit({ type: "trigger", code, dir, x: k.x, voice: trigger(p, k.cls, dir, k.x) });
    }
  }).catch(() => {});
  emit({ type: "trigger", code, dir, x: k.x, voice: null });
  return null;
}

export function select(id, { audition = false } = {}) {
  current = id;
  ready = null;
  emit({ type: "select", id });
  const p = loadPreset(id);
  p.then((preset) => {
    if (current !== id) return;
    ready = preset;
    emit({ type: "ready", id });
    if (audition) playKeys(["KeyF", "KeyJ", "Space"], 110);
  }).catch((e) => stats.errors.push(String(e)));
  return p;
}

/** A few quick keystrokes, like the app's menu does when a sound is picked. */
export function playKeys(codes, spacing = 110, hold = 80) {
  if (!ensureContext()) return;
  codes.forEach((code, i) => {
    setTimeout(() => press(code, "down"), i * spacing);
    setTimeout(() => press(code, "up"), i * spacing + hold);
  });
}

export function setVolume(v) {
  volume = v;
  if (master) master.gain.setTargetAtTime(gainFor(v), ctx.currentTime, 0.015);
  emit({ type: "volume", value: v });
}

// ---------- Preview clips ----------
const previewCache = new Map();
let playing = null; // {src, id, token}

export function stopPreview() {
  if (!playing) return;
  const id = playing.id;
  try { playing.src.onended = null; playing.src.stop(); } catch (_) {}
  playing = null;
  emit({ type: "preview", id, playing: false });
}

export async function togglePreview(id) {
  const wasThis = playing && playing.id === id;
  stopPreview();
  if (wasThis || !ensureContext()) return;
  const token = {};
  playing = { src: { stop() {} }, id, token };
  emit({ type: "preview", id, playing: true });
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

/**
 * Peak envelope of one sample (the preset's first standard key-down), for the
 * waveform line on its card. Decodes without a running context.
 */
export async function envelope(id, points = 96, seconds = 0.16) {
  const m = await loadManifest();
  const def = m.presets.find((x) => x.id === id);
  const file = def.slots.standard.down[0];
  const { buf, lead } = await loadBuffer(file);
  const d = buf.getChannelData(0);
  const start = Math.floor(lead * buf.sampleRate);
  const len = Math.min(d.length - start, Math.floor(buf.sampleRate * seconds));
  const step = Math.max(1, Math.floor(len / points));
  const out = [];
  let peak = 1e-6;
  for (let i = 0; i < points; i++) {
    let mx = 0;
    for (let j = start + i * step, e = Math.min(d.length, j + step); j < e; j++) { const a = Math.abs(d[j]); if (a > mx) mx = a; }
    out.push(mx);
    if (mx > peak) peak = mx;
  }
  return out.map((v) => v / peak);
}

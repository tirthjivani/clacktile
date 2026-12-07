// Quiet handoff: while this page is on screen and focused, ask a running
// Clacktile app to stay silent, so each keystroke is heard once, from the
// page, instead of twice.
//
// The app listens on 127.0.0.1 only (Sources/ClacktileCore/Web) and answers
// only this site's origin (and localhost previews). While the page is visible
// and focused it sends POST /v1/quiet?ms=2500 once a second, and ms=0 the
// moment it is not. Each request can mute the app for at most 5 s, so if the
// page vanishes without saying so (a crash, a closed lid) the app speaks again
// by itself within 2.5 s.
//
// Browsers differ in whether a public https page may reach 127.0.0.1:
//  * Chrome and Edge (142+), and newer Firefox, ask the visitor first (Local
//    Network Access). Nobody should get that prompt just for visiting, so the
//    first contact there waits for a click on "Link the app".
//  * Safari asks nothing, but may treat http://127.0.0.1 as blocked mixed
//    content on an https page. The page checks once, quietly; if nothing
//    answers it says so honestly instead of blaming the app.
//  * A page served from localhost itself (local preview) is never restricted.

const PORTS = [41917, 41918, 41919];
const BEAT_MS = 1000, HOLD_MS = 2500, REPROBE_MS = 10000;
const ua = navigator.userAgent;
const isMac = /Macintosh|Mac OS X/.test(ua) && !(navigator.maxTouchPoints > 1);
const isSafari = /Safari\//.test(ua) && !/Chrome|Chromium|CriOS|Edg|OPR|Firefox|FxiOS/.test(ua);
const isChromium = /Chrome|Chromium|Edg\//.test(ua);
const pageIsLocal = /^(localhost|127\.0\.0\.1|\[::1\])$/.test(location.hostname);

const listeners = new Set();
const state = {
  supported: isMac,
  // idle | checking | needs-link | waiting | linked | absent | safari | denied | unsupported
  status: isMac ? "idle" : "unsupported",
  quiet: false,
  port: null,
  version: null,
  autoRetry: false, // the page will look again by itself when you come back
};

export const bridge = {
  get state() { return { ...state }; },
  on(fn) { listeners.add(fn); fn({ ...state }); return () => listeners.delete(fn); },
  link,
  start,
};

function set(patch) {
  Object.assign(state, patch);
  listeners.forEach((fn) => fn({ ...state }));
}

// Only the 'loopback-network' name: querying older names can crash some
// Chrome builds' renderers (Chrome's own LNA guidance), which try/catch
// cannot stop. Browsers that do not know it throw, and we treat that as
// "unknown".
let permStatus = null;
async function permissionState() {
  if (!navigator.permissions || !navigator.permissions.query) return "unknown";
  try {
    permStatus = await navigator.permissions.query({ name: "loopback-network" });
    return permStatus.state;
  } catch (_) { return "unknown"; }
}

/** Can we look for the app without any chance of a browser prompt? */
let silentOK = false;

function call(port, path, { keepalive = false, timeout = 900 } = {}) {
  const ctl = new AbortController();
  const timer = timeout ? setTimeout(() => ctl.abort(), timeout) : 0;
  return fetch(`http://127.0.0.1:${port}${path}`, {
    method: path.startsWith("/v1/quiet") ? "POST" : "GET",
    mode: "cors",
    cache: "no-store",
    credentials: "omit",
    keepalive,
    signal: keepalive ? undefined : ctl.signal,
  }).then((r) => {
    clearTimeout(timer);
    if (!r.ok) throw new Error("HTTP " + r.status);
    return r.json();
  }, (e) => { clearTimeout(timer); throw e; });
}

/** firstTimeout: the first request may sit behind a permission prompt. */
async function find(firstTimeout = 900) {
  for (let i = 0; i < PORTS.length; i++) {
    try {
      const hello = await call(PORTS[i], "/v1/hello", { timeout: i === 0 ? firstTimeout : 900 });
      if (hello && hello.app === "clacktile" && (hello.api | 0) >= 1) return { port: PORTS[i], version: hello.version || null };
    } catch (_) {}
  }
  return null;
}

let started = false;

/** Decide, once, whether the page may look for the app without asking. */
async function start() {
  if (started || !state.supported) return;
  started = true;
  wire();
  const perm = await permissionState();
  // Watch the permission first, so allowing it in the site settings later
  // (even from 'denied') links without a reload.
  if (permStatus) permStatus.onchange = () => { if (permStatus.state === "granted" && state.status !== "linked") { silentOK = true; probe(); } };
  if (perm === "denied" && !pageIsLocal) return set({ status: "denied" });
  // No prompt is possible: a localhost page, an already granted permission,
  // Safari, or a non-Chromium browser without Local Network Access.
  silentOK = pageIsLocal || perm === "granted" || isSafari || (perm === "unknown" && !isChromium);
  if (silentOK) return probe();
  set({ status: "needs-link" });
}

let lastProbe = 0;
let attempt = 0;
async function probe() {
  const mine = ++attempt;
  lastProbe = performance.now();
  set({ status: "checking" });
  const found = await find();
  if (mine !== attempt || state.status === "linked") return; // a newer attempt won
  if (found) return linked(found);
  set({ status: isSafari && !pageIsLocal ? "safari" : "absent", autoRetry: silentOK });
}

/** The visitor asked for it (this may show the browser's permission prompt). */
async function link() {
  if (!state.supported || state.status === "checking") return false;
  const mine = ++attempt, t0 = performance.now();
  lastProbe = t0;
  set({ status: "checking" });
  const found = await find(60000);
  if (mine !== attempt || state.status === "linked") return state.status === "linked"; // linked meanwhile
  if (found) { silentOK = true; linked(found); return true; }
  const perm = await permissionState();
  if (perm === "granted" || (perm === "unknown" && !isChromium)) silentOK = true;
  if (perm === "denied") set({ status: "denied" });
  // Still 'prompt' after a wait long enough to have been a prompt: it was
  // dismissed. A fast refusal means nothing is listening.
  else if (perm === "prompt" && performance.now() - t0 > 1500 && !isSafari) set({ status: "waiting" });
  else set({ status: isSafari && !pageIsLocal ? "safari" : "absent", autoRetry: silentOK });
  return false;
}

// ---------- Heartbeat ----------

let timer = 0;
const wantsQuiet = () => document.visibilityState === "visible" && document.hasFocus();
let wired = false;

function wire() {
  if (wired) return;
  wired = true;
  window.addEventListener("focus", onReturn);
  window.addEventListener("blur", sync);
  window.addEventListener("pageshow", onReturn);
  document.addEventListener("visibilitychange", onReturn);
  window.addEventListener("pagehide", () => release(true));
}

// Coming back to the page: resume the heartbeat, or look for an app that was
// started (or switched back on) while we were away.
function onReturn() {
  sync();
  if ((state.status === "absent" || state.status === "safari") && silentOK && wantsQuiet()
      && performance.now() - lastProbe > REPROBE_MS) probe();
}

function linked({ port, version }) {
  set({ status: "linked", port, version, autoRetry: false });
  sync();
}

function sync() {
  if (state.status !== "linked") return;
  if (wantsQuiet()) {
    if (!timer) { beat(); timer = setInterval(beat, BEAT_MS); }
  } else if (timer || state.quiet) {
    clearInterval(timer); timer = 0;
    release(false);
  }
}

function beat() {
  if (!wantsQuiet()) return sync();
  call(state.port, `/v1/quiet?ms=${HOLD_MS}`).then(
    (r) => { if (state.quiet !== !!(r && r.quiet)) set({ quiet: !!(r && r.quiet) }); },
    () => {
      // The app quit, turned sounds off, or restarted on another port.
      clearInterval(timer); timer = 0;
      set({ quiet: false });
      silentOK = true; // we reached it before without a prompt
      probe();
    });
}

function release(leaving) {
  if (state.port == null) return;
  call(state.port, "/v1/quiet?ms=0", { keepalive: leaving }).catch(() => {});
  if (state.quiet) set({ quiet: false });
}

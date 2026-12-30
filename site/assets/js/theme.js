// Light or dark. Dark is how the page is served; the class `light` on <html>
// turns it over (site.css). A picked light is kept in localStorage under
// "appearance", and a script in each page's head puts it back before the
// first paint.

const KEY = "appearance";
const root = document.documentElement;
const btn = document.querySelector("[data-theme-btn]");

function set(light) {
  root.classList.toggle("light", light);
  btn.setAttribute("aria-pressed", String(!light));
  // The browser's own bar and scrollbars.
  document.querySelector('meta[name="theme-color"]').content = getComputedStyle(root).getPropertyValue("--bg").trim();
  document.querySelector('meta[name="color-scheme"]').content = light ? "light" : "dark";
}

function turnOver() {
  const light = !root.classList.contains("light");
  set(light);
  try {
    if (light) localStorage.setItem(KEY, "light");
    else localStorage.removeItem(KEY);
  } catch (_) { /* storage may be blocked: it lasts as long as the page is open */ }
}

// The new theme spreads from the switch: a circle growing past the farthest
// corner. Its soft edge is in site.css (theme-flip).
const REVEAL = { duration: 1000, easing: "cubic-bezier(0.22, 1, 0.36, 1)" };
const EDGE = 28; // px: the soft edge, so it clears the corners too
let revealing = false;

function flip() {
  if (revealing) return;
  // No View Transitions, or reduced motion: at once.
  if (!document.startViewTransition || matchMedia("(prefers-reduced-motion: reduce)").matches) { turnOver(); return; }
  const b = btn.getBoundingClientRect();
  const x = b.left + b.width / 2, y = b.top + b.height / 2;
  const r = Math.hypot(Math.max(x, innerWidth - x), Math.max(y, innerHeight - y)) + EDGE;
  revealing = true;
  root.classList.add("theme-flip");
  const t = document.startViewTransition(turnOver);
  // The mask's box widens while its corner moves back by half as much, so the
  // circle's middle stays on the switch.
  t.ready.then(() => root.animate(
    { maskSize: ["0px 0px", `${2 * r}px ${2 * r}px`], maskPosition: [`${x}px ${y}px`, `${x - r}px ${y - r}px`] },
    { ...REVEAL, fill: "forwards", pseudoElement: "::view-transition-new(root)" },
  )).catch(() => {});
  t.finished.finally(() => { revealing = false; root.classList.remove("theme-flip"); });
}

btn.addEventListener("click", (e) => {
  flip();
  // After a mouse or touch press it lets go of focus, so Space plays the
  // keyboard again (see main.js). Keyboard users keep their place.
  if (e.detail > 0) btn.blur();
});
set(root.classList.contains("light"));

// Coming back to a page the browser kept: it may have been turned over on the other one.
addEventListener("pageshow", (e) => {
  if (!e.persisted) return;
  try { set(localStorage.getItem(KEY) === "light"); } catch (_) { /* stays as it is */ }
});

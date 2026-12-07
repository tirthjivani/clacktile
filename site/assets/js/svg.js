// Small SVG helpers shared by the hero drawings (keyboard.js, typewriter.js).

export const NS = "http://www.w3.org/2000/svg";

export const el = (tag, attrs = {}, parent) => {
  const n = document.createElementNS(NS, tag);
  for (const k in attrs) n.setAttribute(k, attrs[k]);
  if (parent) parent.appendChild(n);
  return n;
};

// Sets an attribute only when its value changes. The legends' sizes and
// anchors almost never do, and skipping them keeps a turn cheap.
export function setOnce(node, name, value) {
  const key = "_" + name;
  if (node[key] === value) return;
  node[key] = value;
  node.setAttribute(name, value);
}

// Height of a line of capitals or ascenders, as a share of the font size:
// how far a label shifts so that, turned round, it covers the same strip.
export const CAP = 0.72;

/** An SVG matrix from planeMatrix, optionally turned half round within its plane. */
export function matrixOf(m, flip) {
  const s = flip ? -1 : 1;
  return `matrix(${(m[0] * s).toFixed(3)} ${(m[1] * s).toFixed(3)} ${(m[2] * s).toFixed(3)} ${(m[3] * s).toFixed(3)} ${m[4].toFixed(3)} ${m[5].toFixed(3)})`;
}

export function clamp(v, a, b) { return Math.max(a, Math.min(b, v)); }

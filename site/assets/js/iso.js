// The one projection every Clacktile drawing uses: an orthographic camera
// looking down at a ground plane, like a technical illustration. The default
// angles give true isometric (30° lines); the keyboard lets you orbit away
// from them. Pure functions, no DOM: brand assets are generated from the same
// code in Node (site/tools/brand-assets.mjs).
//
// World axes: x to the right along the keyboard, y toward its front edge,
// z up. Screen axes: x right, y down. 1 unit = 1u = 19.05 mm (one key).

export const ISO_PITCH = Math.atan(Math.SQRT1_2) * 180 / Math.PI; // 35.264°: true isometric
// Within 1.5° of facing a side square on, a block counts as facing it.
const LEVEL = Math.sin(1.5 * Math.PI / 180);

export class Camera {
  constructor({ yaw = -45, pitch = ISO_PITCH, scale = 40 } = {}) {
    this.scale = scale;
    this.set(yaw, pitch);
  }

  set(yaw, pitch) {
    this.yaw = yaw;
    this.pitch = pitch;
    const t = yaw * Math.PI / 180, p = pitch * Math.PI / 180;
    this.ct = Math.cos(t); this.st = Math.sin(t);
    this.sp = Math.sin(p); this.cp = Math.cos(p);
    return this;
  }

  project(x, y, z = 0) {
    const s = this.scale;
    return [(x * this.ct - y * this.st) * s, ((x * this.st + y * this.ct) * this.sp - z * this.cp) * s];
  }

  /** Larger is nearer to the viewer. */
  depth(x, y, z = 0) {
    return (x * this.st + y * this.ct) * this.cp + z * this.sp;
  }

  /**
   * Affine map from a horizontal plane at height z (plane coordinates u along
   * x, v along y, origin at world (x0, y0)) to the screen, as an SVG matrix.
   * Text drawn in plane units then lies flat on that plane.
   */
  planeMatrix(x0, y0, z) {
    const s = this.scale;
    const [ox, oy] = this.project(x0, y0, z);
    return [this.ct * s, this.st * this.sp * s, -this.st * s, this.ct * this.sp * s, ox, oy];
  }
}

/** Rounded rectangle in a horizontal plane, as a closed ring of [x, y]. */
export function roundRect(x0, y0, x1, y1, r, steps = 5) {
  r = Math.max(0, Math.min(r, (x1 - x0) / 2, (y1 - y0) / 2));
  const corners = [[x1 - r, y0 + r, -90], [x1 - r, y1 - r, 0], [x0 + r, y1 - r, 90], [x0 + r, y0 + r, 180]];
  const out = [];
  for (const [cx, cy, a0] of corners) {
    for (let i = 0; i <= steps; i++) {
      const a = (a0 + 90 * i / steps) * Math.PI / 180;
      out.push([cx + r * Math.cos(a), cy + r * Math.sin(a)]);
    }
  }
  return out;
}

/** Circle in a horizontal plane. */
export function circle(cx, cy, r, steps = 48) {
  const out = [];
  for (let i = 0; i < steps; i++) {
    const a = i / steps * Math.PI * 2;
    out.push([cx + r * Math.cos(a), cy + r * Math.sin(a)]);
  }
  return out;
}

export function projectRing(cam, ring, z) {
  return ring.map(([x, y]) => cam.project(x, y, z));
}

/** Convex hull (Andrew's monotone chain) of screen points. */
export function hull(points) {
  const p = points.slice().sort((a, b) => a[0] - b[0] || a[1] - b[1]);
  if (p.length < 3) return p;
  const cross = (o, a, b) => (a[0] - o[0]) * (b[1] - o[1]) - (a[1] - o[1]) * (b[0] - o[0]);
  const lower = [], upper = [];
  for (const q of p) {
    while (lower.length >= 2 && cross(lower[lower.length - 2], lower[lower.length - 1], q) <= 0) lower.pop();
    lower.push(q);
  }
  for (let i = p.length - 1; i >= 0; i--) {
    const q = p[i];
    while (upper.length >= 2 && cross(upper[upper.length - 2], upper[upper.length - 1], q) <= 0) upper.pop();
    upper.push(q);
  }
  upper.pop(); lower.pop();
  return lower.concat(upper);
}

const f = (n) => (Math.round(n * 100) / 100).toString();

export function pathOf(points, close = true) {
  if (!points.length) return "";
  let d = "M" + f(points[0][0]) + " " + f(points[0][1]);
  for (let i = 1; i < points.length; i++) d += "L" + f(points[i][0]) + " " + f(points[i][1]);
  return close ? d + "Z" : d;
}

export function lineOf(a, b) {
  return "M" + f(a[0]) + " " + f(a[1]) + "L" + f(b[0]) + " " + f(b[1]);
}

/**
 * A tapered, rounded block standing on z0: a keycap, a case, a plate.
 * Returns screen paths for its silhouette (the convex hull of the bottom and
 * top outlines: walls included), its top face, the nearest vertical ridge,
 * and an optional inner line on the top face (the dish of a keycap).
 *
 *   box = {x0, y0, x1, y1, z0, h, r, rTop, taper, dish}
 */
export function block(cam, b) {
  const t = b.taper || 0;
  const rTop = b.rTop ?? b.r;
  const bottom = roundRect(b.x0, b.y0, b.x1, b.y1, b.r);
  const top = roundRect(b.x0 + t, b.y0 + t, b.x1 - t, b.y1 - t, rTop);
  const zTop = b.z0 + b.h;
  const pb = projectRing(cam, bottom, b.z0);
  const pt = projectRing(cam, top, zTop);
  const out = {
    body: pathOf(hull(pb.concat(pt))),
    top: pathOf(pt),
    ridge: "",
    dish: "",
  };
  // The vertical edge nearest the viewer, drawn as a line (the walls are
  // smooth curves at the corners, so the hull alone would lose it). Looking
  // straight at a side, its two corners are equally near: both get a line,
  // so the view stays symmetric.
  if (b.h > 0.02) {
    const level = Math.abs(cam.st) < LEVEL || Math.abs(cam.ct) < LEVEL;
    const sx = Math.abs(cam.st) < LEVEL ? 0 : cam.st, sy = Math.abs(cam.ct) < LEVEL ? 0 : cam.ct;
    let best = -Infinity, bi = 0;
    const near = [];
    for (let i = 0; i < bottom.length; i++) {
      if (level) {
        const dd = bottom[i][0] * sx + bottom[i][1] * sy;
        if (dd > best + 1e-9) { best = dd; near.length = 0; }
        if (dd > best - 1e-9) near.push(i);
      } else {
        const dd = cam.depth(bottom[i][0], bottom[i][1], b.z0);
        if (dd > best) { best = dd; bi = i; }
      }
    }
    const ends = level ? [near[0], near[near.length - 1]] : [bi];
    out.ridge = ends.map((i) => lineOf(pb[i], pt[i])).join("");
  }
  if (b.dish) {
    const d = b.dish;
    out.dish = pathOf(projectRing(cam, roundRect(b.x0 + t + d, b.y0 + t + d, b.x1 - t - d, b.y1 - t - d, Math.max(0, rTop - d * 0.5)), zTop));
  }
  return out;
}

/** Screen-space bounds of a set of world points. */
export function bounds(cam, pts) {
  let x0 = Infinity, y0 = Infinity, x1 = -Infinity, y1 = -Infinity;
  for (const [x, y, z] of pts) {
    const [sx, sy] = cam.project(x, y, z);
    if (sx < x0) x0 = sx; if (sx > x1) x1 = sx;
    if (sy < y0) y0 = sy; if (sy > y1) y1 = sy;
  }
  return { x0, y0, x1, y1, w: x1 - x0, h: y1 - y0 };
}

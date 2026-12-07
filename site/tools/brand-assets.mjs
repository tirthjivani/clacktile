// Generates the Clacktile mark from the same projection the site draws with
// (assets/js/iso.js), so the logo, the favicon and the hero keyboard share one
// geometry: a single keycap in true isometric, 1u square, 0.5u tall, tapered.
//
//   node site/tools/brand-assets.mjs            writes site/assets/brand/*.svg
//   node site/tools/brand-assets.mjs --print    prints the mark's paths only

import { writeFileSync, mkdirSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { Camera, block, bounds } from "../assets/js/iso.js";

const here = dirname(fileURLToPath(import.meta.url));
const out = join(here, "..", "assets", "brand");

/** The mark: one keycap. Returns paths plus a tight viewBox. */
export function mark({ scale = 20, press = 0 } = {}) {
  const cam = new Camera({ scale });
  const h = 0.5, z0 = -press * 0.16;
  const cap = block(cam, { x0: 0, y0: 0, x1: 1, y1: 1, z0, h, r: 0.13, rTop: 0.1, taper: 0.15, dish: 0.08 });
  const b = bounds(cam, [[0, 0, z0], [1, 0, z0], [0, 1, z0], [1, 1, z0], [0, 0, z0 + h], [1, 0, z0 + h], [0, 1, z0 + h], [1, 1, z0 + h]]);
  return { ...cap, viewBox: [b.x0, b.y0, b.w, b.h].map((n) => +n.toFixed(2)) };
}

function pad(vb, p) { return [vb[0] - p, vb[1] - p, vb[2] + p * 2, vb[3] + p * 2].map((n) => +n.toFixed(2)); }

function markSVG({ stroke = "#ededed", topFill = "#3b3b3b", bodyFill = "#262626", sw = 1.6, bg = null, padding = 2.5, size = null } = {}) {
  const m = mark();
  let vb = pad(m.viewBox, padding);
  let bgRect = "";
  if (bg) {
    // Square tile behind the cap (app-icon style), cap centred.
    const s = Math.max(vb[2], vb[3]) * 1.22;
    const cx = vb[0] + vb[2] / 2, cy = vb[1] + vb[3] / 2;
    vb = [cx - s / 2, cy - s / 2, s, s].map((n) => +n.toFixed(2));
    bgRect = `<rect x="${vb[0]}" y="${vb[1]}" width="${s.toFixed(2)}" height="${s.toFixed(2)}" rx="${(s * 0.225).toFixed(2)}" fill="${bg}"/>`;
  }
  const dims = size ? ` width="${size}" height="${size}"` : "";
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="${vb.join(" ")}"${dims}>${bgRect}` +
    `<g fill="none" stroke="${stroke}" stroke-width="${sw}" stroke-linejoin="round" stroke-linecap="round">` +
    `<path d="${m.body}" fill="${bodyFill}"/><path d="${m.top}" fill="${topFill}"/>` +
    `<path d="${m.ridge}"/><path d="${m.dish}" stroke-opacity=".45"/></g></svg>\n`;
}

if (process.argv.includes("--print")) {
  console.log(JSON.stringify(mark(), null, 1));
} else {
  mkdirSync(out, { recursive: true });
  writeFileSync(join(out, "mark.svg"), markSVG());
  writeFileSync(join(out, "mark-light.svg"), markSVG({ stroke: "#1c1c1c", topFill: "#e6e6e6", bodyFill: "#f4f4f4" }));
  writeFileSync(join(out, "favicon.svg"), markSVG({ bg: "#1c1c1c", sw: 1.8, padding: 1 }));
  writeFileSync(join(out, "app-tile.svg"), markSVG({ bg: "#232323", sw: 1.4, padding: 1, size: 512 }));
  console.log("wrote", ["mark.svg", "mark-light.svg", "favicon.svg", "app-tile.svg"].map((f) => join(out, f)).join("\n      "));
}

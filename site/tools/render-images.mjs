// Renders the raster brand images from their SVG/HTML sources: the favicon
// PNGs, the Apple touch icon and the share image. It drives an already
// running Ardia browser through its `ardia` command (Settings > Advanced >
// "Let the ardia command control Ardia"), so nothing needs installing.
// Needs the site served locally:
//
//   (cd site && python3 -m http.server 8765 --bind 127.0.0.1) &
//   node site/tools/render-images.mjs http://127.0.0.1:8765

import { execFileSync } from "node:child_process";
import { writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

const base = (process.argv[2] || "http://127.0.0.1:8765").replace(/\/$/, "");
const site = join(dirname(fileURLToPath(import.meta.url)), "..");
const SESSION = "clacktile-render";

function ardia(args, input) {
  const out = execFileSync("ardia", ["browse", "--session", SESSION, "--json", ...args], {
    input,
    encoding: "utf8",
    maxBuffer: 64 * 1024 * 1024,
  });
  const res = JSON.parse(out);
  if (!res.success) throw new Error(`ardia browse ${args[0]}: ${res.error}`);
  return res.data;
}

try {
  // The share image: og.html at exactly 1200 x 630 CSS px, one device pixel each.
  ardia(["open", `${base}/tools/og.html`]);
  ardia(["set", "viewport", "1200", "630", "1"]);
  ardia(["wait", "body[data-ready]"]);
  ardia(["wait", "400"]);
  ardia(["screenshot", join(site, "assets/og.png")]);

  // Icons: draw the favicon SVG into a canvas in the page (same origin, so the
  // canvas stays readable) and take its PNG, which keeps the transparency.
  for (const [size, out] of [[32, "assets/icons/favicon-32.png"], [180, "assets/icons/apple-touch-icon.png"]]) {
    const { result } = ardia(["eval", "--stdin"], `(async () => {
      const img = new Image();
      img.src = "/assets/brand/favicon.svg";
      await img.decode();
      const c = document.createElement("canvas");
      c.width = c.height = ${size};
      c.getContext("2d").drawImage(img, 0, 0, ${size}, ${size});
      return c.toDataURL("image/png");
    })()`);
    writeFileSync(join(site, out), Buffer.from(result.split(",")[1], "base64"));
  }
} finally {
  try { ardia(["close"]); } catch (_) {}
}
console.log("wrote assets/og.png, assets/icons/favicon-32.png, assets/icons/apple-touch-icon.png");

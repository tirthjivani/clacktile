// Renders the DMG window background (site/tools/dmg.html) at 1x and 2x and
// joins them into Resources/dmg/background.tiff, which scripts/release.sh
// puts in every DMG. Like render-images.mjs it drives Ardia through its
// `ardia` command and needs the site served locally:
//
//   (cd site && python3 -m http.server 8765 --bind 127.0.0.1) &
//   node site/tools/render-dmg.mjs http://127.0.0.1:8765

import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

const base = (process.argv[2] || "http://127.0.0.1:8765").replace(/\/$/, "");
const root = join(dirname(fileURLToPath(import.meta.url)), "..", "..");
const out = join(root, "Resources", "dmg", "background.tiff");
const tmp = mkdtempSync(join(tmpdir(), "clacktile-dmg-"));

function shot(scale, path) {
  const session = `clacktile-dmg-${scale}x`;
  const ardia = (...args) => {
    const res = JSON.parse(execFileSync("ardia", ["browse", "--session", session, "--json", ...args], { encoding: "utf8" }));
    if (!res.success) throw new Error(`ardia browse ${args[0]}: ${res.error}`);
    return res.data;
  };
  try {
    // The viewport can only be set on a tab that has not been shown yet.
    ardia("open", `${base}/tools/dmg.html`);
    ardia("set", "viewport", "1400", "900", String(scale));
    ardia("open", `${base}/tools/dmg.html`);
    ardia("wait", "body[data-ready]");
    ardia("wait", "300");
    ardia("screenshot", path);
  } finally {
    try { ardia("close"); } catch (_) {}
  }
}

try {
  shot(1, join(tmp, "bg.png"));
  shot(2, join(tmp, "bg@2x.png"));
  execFileSync("tiffutil", ["-cathidpicheck", join(tmp, "bg.png"), join(tmp, "bg@2x.png"), "-out", out], { stdio: "inherit" });
  console.log(`wrote ${out}`);
} finally {
  rmSync(tmp, { recursive: true, force: true });
}

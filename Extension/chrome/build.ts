// Builds dist/: sw.js (service worker), content.js (injected on demand), manifest.json, icons.
import { mkdirSync, readFileSync, writeFileSync, cpSync, existsSync } from "node:fs";

mkdirSync("dist/icons", { recursive: true });
const sw = await Bun.build({ entrypoints: ["src/sw.ts"], outdir: "dist", target: "browser", format: "esm", minify: false });
const content = await Bun.build({ entrypoints: ["src/content/index.ts"], outdir: "dist", target: "browser", format: "iife", naming: "content.js" });
for (const r of [sw, content]) if (!r.success) { console.error(r.logs); process.exit(1); }
const key = readFileSync("extension-key.pub.b64", "utf8").trim();
writeFileSync("dist/manifest.json", readFileSync("manifest.template.json", "utf8").replace("__KEY__", key));
if (existsSync("icons/omi-128.png")) cpSync("icons", "dist/icons", { recursive: true });
console.log("built dist/ for extension", readFileSync("extension-id.txt", "utf8").trim());

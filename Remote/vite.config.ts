import { tanstackStart } from "@tanstack/react-start/plugin/vite";
import viteReact from "@vitejs/plugin-react";
import { mkdirSync, writeFileSync } from "node:fs";
import { join, relative } from "node:path";
import { defineConfig, type Plugin } from "vite";

const root = import.meta.dirname;

/**
 * Lists the packages whose code went into the build, for the app's third-party notices
 * (scripts/bundle-notices.mjs): the app ships the build, not node_modules.
 */
function bundledPackages(): Plugin {
  const packages = new Set<string>();
  return {
    name: "tncode-bundled-packages",
    generateBundle() {
      for (const id of this.getModuleIds()) {
        const file = id.replace(/^\0/, "").split("?")[0] ?? "";
        const at = file.lastIndexOf("/node_modules/");
        const name = /^(?:@[^/]+\/)?[^/]+/.exec(file.slice(at + "/node_modules/".length))?.[0];
        if (at >= 0 && name) packages.add(relative(root, join(file.slice(0, at), "node_modules", name)));
      }
    },
    closeBundle() {
      mkdirSync(join(root, "dist"), { recursive: true });
      writeFileSync(join(root, "dist/bundled-packages.json"), JSON.stringify([...packages].sort(), null, 2) + "\n");
    },
  };
}

export default defineConfig({
  plugins: [tanstackStart(), viteReact(), bundledPackages()],
  // The app ships the built server without node_modules.
  ssr: { noExternal: true },
});

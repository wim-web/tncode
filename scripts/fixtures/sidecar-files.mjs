import assert from "node:assert/strict";
import { readdirSync } from "node:fs";

export function sidecarRuntimeFiles(sidecarDir) {
  const files = readdirSync(sidecarDir)
    .filter(name => name.endsWith(".mjs") && !name.endsWith(".test.mjs"))
    .sort();
  assert(files.includes("worker.mjs"), `Expected worker.mjs in ${sidecarDir}.`);
  return files;
}

export function sidecarTestFiles(sidecarDir) {
  const files = readdirSync(sidecarDir)
    .filter(name => name.endsWith(".test.mjs"))
    .sort();
  assert(files.length > 0, `Expected Sidecar/*.test.mjs files in ${sidecarDir}.`);
  return files;
}

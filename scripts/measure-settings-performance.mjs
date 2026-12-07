import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { loadavg, tmpdir } from "node:os";
import { join, resolve } from "node:path";

const usage = `Usage: node scripts/measure-settings-performance.mjs [--runs N] [--tree CHECKOUT]... [--out FILE]
Measures main-thread scroll performance across Settings pages (keybindings, appearance, providers,
threads) in an offscreen release-built window that is never shown.`;

const options = { runs: 5, trees: [], out: null };
const args = process.argv.slice(2);
for (let index = 0; index < args.length; index += 1) {
  const value = args[index + 1];
  if (args[index] === "--help") {
    console.log(usage);
    process.exit(0);
  } else if (args[index] === "--runs" && Number.isInteger(Number(value)) && Number(value) > 0) {
    options.runs = Number(value);
  } else if (args[index] === "--tree" && value) {
    options.trees.push(resolve(value));
  } else if (args[index] === "--out" && value) {
    options.out = resolve(value);
  } else {
    console.error(usage);
    process.exit(2);
  }
  index += 1;
}
if (options.trees.length === 0) options.trees.push(resolve(import.meta.dirname, ".."));

const build = ["-c", "release", "-Xswiftc", "-enable-testing", "--scratch-path", ".build/performance"];
const median = values => {
  const sorted = [...values].sort((a, b) => a - b);
  const middle = sorted.length >> 1;
  return sorted.length % 2 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2;
};

const buildEnv = Object.fromEntries(
  Object.entries(process.env).filter(([k]) => !k.startsWith("GIT_CONFIG_"))
);
for (const tree of options.trees) {
  console.log(`Building ${tree}`);
  const built = spawnSync("swift", ["build", "--build-tests", ...build], { cwd: tree, env: buildEnv, stdio: ["ignore", "inherit", "inherit"] });
  if (built.status !== 0) {
    console.error(`The release test build failed in ${tree}.`);
    process.exit(1);
  }
}

const output = mkdtempSync(join(tmpdir(), "tncode-settings-perf-"));
const runs = options.trees.map(() => []);
let failed = false;
try {
  for (let run = 0; run < options.runs; run += 1) {
    for (const [index, tree] of options.trees.entries()) {
      const folder = join(output, `${index}-${run}`);
      const test = spawnSync("swift", ["test", ...build, "--skip-build", "--filter",
        "SettingsPerformanceTests/testMeasureSettingsScroll"], {
        cwd: tree, encoding: "utf8",
        env: { ...buildEnv, TNCODE_DESIGN_SNAPSHOTS: folder },
      });
      let report;
      try {
        report = JSON.parse(readFileSync(join(folder, "settings-performance.json"), "utf8"));
      } catch {
        console.error(`Run ${run + 1} wrote no report in ${tree}.\n${test.stdout}\n${test.stderr}`);
        process.exit(1);
      }
      if (test.status !== 0 || report.configuration !== "release") failed = true;
      runs[index].push(report);
      console.log(`run ${run + 1}/${options.runs} ${tree}: load ${loadavg()[0].toFixed(1)}`);
    }
  }
} finally {
  rmSync(output, { recursive: true, force: true });
}

const summaries = options.trees.map((tree, index) => ({
  tree,
  scenarios: runs[index][0].scenarios.map(({ name }) => {
    const each = runs[index].map(report => report.scenarios.find(scenario => scenario.name === name));
    const medians = each.filter(scenario => scenario.median !== undefined).map(scenario => scenario.median);
    const p95s = each.filter(scenario => scenario.p95 !== undefined).map(scenario => scenario.p95);
    return {
      name,
      median: medians.length ? median(medians) : null,
      p95: p95s.length ? median(p95s) : null,
      min: medians.length ? Math.min(...medians) : null,
      max: medians.length ? Math.max(...medians) : null,
      actions: each.reduce((sum, scenario) => sum + scenario.actions, 0),
      errors: each.reduce((sum, scenario) => sum + scenario.errors, 0),
      skipped: each.find(scenario => scenario.skipped)?.skipped ?? null,
    };
  }),
  diagnostics: runs[index][0].diagnostics,
}));

const ms = value => (value === null ? "-" : value.toFixed(2));
for (const [index, summary] of summaries.entries()) {
  console.log(`\n${summary.tree} (${options.runs} runs, main-thread CPU ms per scroll step)`);
  console.log("scenario            median     p95   range            actions  errors" + (index > 0 ? "  of first" : ""));
  for (const scenario of summary.scenarios) {
    const first = summaries[0].scenarios.find(other => other.name === scenario.name);
    const share = index > 0 && scenario.median !== null && first?.median
      ? `  ${((scenario.median / first.median) * 100).toFixed(0)}%` : "";
    console.log([scenario.name.padEnd(19), ms(scenario.median).padStart(6), " ", ms(scenario.p95).padStart(6), "  ",
      `${ms(scenario.min)}-${ms(scenario.max)}`.padEnd(15), String(scenario.actions).padStart(8),
      String(scenario.errors).padStart(8), share, scenario.skipped ? `  skipped: ${scenario.skipped}` : ""].join(""));
    if (scenario.errors > 0) failed = true;
  }
  console.log("\nDiagnostics (run 1):");
  for (const d of summary.diagnostics) {
    console.log(`  ${d.page.padEnd(14)} doc ${Math.round(d.documentHeightBefore)}->${Math.round(d.documentHeightAfter)}pt ` +
      `maxY=${Math.round(d.maxReachedY)} settleMax=${d.maxSettlePasses} views=${d.nsViewCount} ` +
      `scrollL=${d.scrollLayerCount}(sh=${d.scrollShadowLayerCount}/unp=${d.scrollUnpathedShadowLayerCount},flt=${d.scrollFilteredLayerCount}) ` +
      `hostL=${d.hostLayerCount}(sh=${d.hostShadowLayerCount}/unp=${d.hostUnpathedShadowLayerCount},flt=${d.hostFilteredLayerCount}) ` +
      `px=${d.pixelsChanged}`);
  }
}
if (options.out) {
  writeFileSync(options.out, JSON.stringify({ runs: options.runs, summaries, reports: runs }, null, 2));
  console.log(`\nWrote ${options.out}`);
}
if (failed) {
  console.error("\nA run failed, ran a debug build, or an action did not take effect. The numbers above are not a result.");
  process.exit(1);
}

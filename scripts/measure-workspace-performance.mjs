import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { loadavg, tmpdir } from "node:os";
import { join, resolve } from "node:path";

const usage = `Usage: node scripts/measure-workspace-performance.mjs [--runs N] [--workload small|typical|large]
                                                      [--tree CHECKOUT]... [--out FILE]
Measures what one action costs the workspace view on the main thread: a typed key, a scroll step,
a resize step, a thread switch and a streamed chunk of a reply. Builds the tests for release and
runs WorkspacePerformanceTests N times (5 by default) in an offscreen window that is never shown.
WorkspacePerformanceTests.swift says what each scenario's action is.

Prints, per scenario, the median over the runs of each run's median CPU milliseconds per action,
the range of those medians, the median of each run's 95th percentile (what a hitch costs), and
how many actions ran and failed. With two or more --tree
checkouts, each of which holds Tests/tncodeTests/WorkspacePerformanceTests.swift, the runs
alternate between them and the last column compares each with the first.`;

const options = { runs: 5, workload: "typical", trees: [], out: null };
const args = process.argv.slice(2);
for (let index = 0; index < args.length; index += 1) {
  const value = args[index + 1];
  if (args[index] === "--help") {
    console.log(usage);
    process.exit(0);
  } else if (args[index] === "--runs" && Number.isInteger(Number(value)) && Number(value) > 0) {
    options.runs = Number(value);
  } else if (args[index] === "--workload" && ["small", "typical", "large"].includes(value)) {
    options.workload = value;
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

// Release with testing enabled, in its own folder so it leaves the app's release build alone.
const build = ["-c", "release", "-Xswiftc", "-enable-testing", "--scratch-path", ".build/performance"];
const median = values => {
  const sorted = [...values].sort((a, b) => a - b);
  const middle = sorted.length >> 1;
  return sorted.length % 2 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2;
};

for (const tree of options.trees) {
  console.log(`Building ${tree}`);
  const built = spawnSync("swift", ["build", "--build-tests", ...build], { cwd: tree, stdio: ["ignore", "ignore", "inherit"] });
  if (built.status !== 0) {
    console.error(`The release test build failed in ${tree}.`);
    process.exit(1);
  }
}

const output = mkdtempSync(join(tmpdir(), "tncode-performance-"));
const runs = options.trees.map(() => []);
let failed = false;
try {
  for (let run = 0; run < options.runs; run += 1) {
    for (const [index, tree] of options.trees.entries()) {
      const folder = join(output, `${index}-${run}`);
      const test = spawnSync("swift", ["test", ...build, "--skip-build", "--filter",
        "WorkspacePerformanceTests/testMeasureWorkspaceUpdates"], {
        cwd: tree, encoding: "utf8",
        env: { ...process.env, TNCODE_DESIGN_SNAPSHOTS: folder, TNCODE_PERF_WORKLOAD: options.workload },
      });
      let report;
      try {
        report = JSON.parse(readFileSync(join(folder, "workspace-performance.json"), "utf8"));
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
    const medians = each.filter(scenario => scenario?.median !== undefined).map(scenario => scenario.median);
    const tails = each.filter(scenario => scenario?.p95 !== undefined).map(scenario => scenario.p95);
    return {
      name,
      median: medians.length ? median(medians) : null,
      p95: tails.length ? median(tails) : null,
      min: medians.length ? Math.min(...medians) : null,
      max: medians.length ? Math.max(...medians) : null,
      actions: each.reduce((sum, scenario) => sum + (scenario?.actions ?? 0), 0),
      errors: each.reduce((sum, scenario) => sum + (scenario?.errors ?? 0), 0),
      skipped: each.find(scenario => scenario?.skipped)?.skipped ?? null,
    };
  }),
}));

const ms = value => (value === null ? "-" : value.toFixed(2));
for (const [index, summary] of summaries.entries()) {
  console.log(`\n${summary.tree} (${options.workload}, ${options.runs} runs, main-thread CPU ms per action)`);
  console.log("scenario       median    range                p95  actions  errors" + (index > 0 ? "  of first (median, p95)" : ""));
  for (const scenario of summary.scenarios) {
    const first = summaries[0].scenarios.find(other => other.name === scenario.name);
    const percent = (value, base) => (value !== null && base ? `${((value / base) * 100).toFixed(0)}%` : "-");
    const share = index > 0 ? `  ${percent(scenario.median, first?.median)}, ${percent(scenario.p95, first?.p95)}` : "";
    console.log([scenario.name.padEnd(14), ms(scenario.median).padStart(6), "  ",
      `${ms(scenario.min)}-${ms(scenario.max)}`.padEnd(15), ms(scenario.p95).padStart(9), String(scenario.actions).padStart(9),
      String(scenario.errors).padStart(8), share, scenario.skipped ? `  skipped: ${scenario.skipped}` : ""].join(""));
    if (scenario.errors > 0) failed = true;
  }
}
if (options.out) {
  writeFileSync(options.out, JSON.stringify({ workload: options.workload, runs: options.runs, summaries, reports: runs }, null, 2));
  console.log(`\nWrote ${options.out}`);
}
if (failed) {
  console.error("\nA run failed, ran a debug build, or an action did not take effect. The numbers above are not a result.");
  process.exit(1);
}

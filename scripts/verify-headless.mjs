import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { once } from "node:events";
import { existsSync, mkdtempSync, readFileSync, realpathSync, rmSync } from "node:fs";
import { constants, tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { withModelRoutingFixture } from "./fixtures/model-routing.mjs";
import { sidecarTestFiles } from "./fixtures/sidecar-files.mjs";

const usage = `Usage: node scripts/verify-headless.mjs
Runs Pi worker and session fixtures on loopback HTTP, checkout Git, and every
Swift test that does not create AppKit windows. Requires macOS, Swift 6.2+,
Node.js 22.19+, and the pinned Sidecar and Remote dependencies. From tncode, install them with
npm --prefix Sidecar ci --ignore-scripts --omit=optional --omit=peer and
npm --prefix Remote ci --ignore-scripts.

Swift tests that create AppKit windows skip unless TNCODE_TEST_DESKTOP=dedicated.
Run them, verify-app.mjs, verify-file-drops.mjs, and verify-native-paste.mjs in a
separate macOS session.`;

if (process.argv.length > 2) {
  if (process.argv.length === 3 && process.argv[2] === "--help") console.log(usage);
  else {
    console.error(usage);
    process.exitCode = 2;
  }
} else {
  try {
    await verify();
  } catch (error) {
    console.error(`Headless verification failed. ${error.message}`);
    process.exitCode ||= 1;
  }
}

async function verify() {
  assert.equal(process.platform, "darwin", "The Swift tests require macOS.");
  const workspace = resolve(import.meta.dirname, "..");
  const sidecar = join(workspace, "Sidecar");
  const sdk = "node_modules/@earendil-works/pi-coding-agent";
  const manifest = join(sidecar, sdk, "package.json");
  const locked = JSON.parse(readFileSync(join(sidecar, "package-lock.json"), "utf8")).packages[sdk].version;
  assert(existsSync(manifest) && JSON.parse(readFileSync(manifest, "utf8")).version === locked,
    "Install the pinned Pi SDK with npm --prefix Sidecar ci --ignore-scripts --omit=optional --omit=peer from tncode.");
  const remote = join(workspace, "Remote");
  const start = "node_modules/@tanstack/react-start";
  const startManifest = join(remote, start, "package.json");
  assert(existsSync(startManifest) && JSON.parse(readFileSync(startManifest, "utf8")).version ===
    JSON.parse(readFileSync(join(remote, "package-lock.json"), "utf8")).packages[start].version,
    "Install the pinned Remote dependencies with npm --prefix Remote ci --ignore-scripts from tncode.");
  const developer = spawnSync("/usr/bin/xcode-select", ["--print-path"], { encoding: "utf8" });
  assert(developer.status === 0 && existsSync(developer.stdout.trim()),
    "Select an installed Xcode toolchain before running the Swift checks.");

  const root = realpathSync(mkdtempSync(join(tmpdir(), "pi-headless-")));
  const environment = {
    PATH: "/usr/bin:/bin:/usr/sbin:/sbin",
    HOME: root,
    PI_CODING_AGENT_DIR: join(root, "pi-agent"),
    TMPDIR: root,
    SHELL: "/bin/sh",
    LC_ALL: "C",
    GIT_CONFIG_GLOBAL: "/dev/null",
    GIT_CONFIG_NOSYSTEM: "1",
    GIT_TERMINAL_PROMPT: "0",
    ...(process.env.DEVELOPER_DIR && { DEVELOPER_DIR: process.env.DEVELOPER_DIR }),
  };

  async function run(label, executable, args, { env = environment, showStdout = true, cwd = workspace } = {}) {
    console.log(`\n${label}`);
    const child = spawn(executable, args, { cwd, env, stdio: ["ignore", "pipe", "pipe"] });
    const outputs = [[child.stdout, showStdout ? process.stdout : null], [child.stderr, process.stderr]];
    const logs = outputs.map(([source, destination]) => {
      let log = "";
      source.setEncoding("utf8").on("data", chunk => {
        log += chunk;
        destination?.write(chunk);
      });
      return () => log;
    });
    const [status, signal] = await once(child, "close");
    if (status !== 0) {
      process.exitCode = status ?? 128 + constants.signals[signal];
      throw new Error(`${label} exited with ${signal ?? status}.`);
    }
    return logs.map(read => read());
  }

  // Every XCTest runs. Tests that create AppKit windows skip themselves outside a dedicated desktop.
  const desktopSkip = readFileSync(join(workspace, "Tests/tncodeTests/TestDesktop.swift"), "utf8")
    .match(/^let testDesktopSkipMessage = "(.+)"$/m)?.[1];
  assert(desktopSkip, "Tests/tncodeTests/TestDesktop.swift must define testDesktopSkipMessage.");
  // These tests run only from their own setup.
  const optIn = new Set([
    "DesignSnapshotTests/testRenderDesignSnapshots", // TNCODE_DESIGN_SNAPSHOTS
    "T3PopupSnapshotTests/testRenderPopups", // TNCODE_DESIGN_SNAPSHOTS
    "AgentQuestionSnapshotTests/testRenderQuestionCards", // TNCODE_DESIGN_SNAPSHOTS
    "PullRequestDetailsSnapshotTests/testRenderPullRequestDetails", // TNCODE_DESIGN_SNAPSHOTS
    "PullRequestDetailsSnapshotTests/testRenderMergeButtonStates", // TNCODE_DESIGN_SNAPSHOTS
    "PullRequestDetailsSnapshotTests/testMeasureTabContent", // TNCODE_DESIGN_SNAPSHOTS
    "PullRequestDetailsSnapshotTests/testOpeningTabsWhileOlderHistoryIsPending", // TNCODE_DESIGN_SNAPSHOTS
    "ComposerViewUpdateTests/testWhatTheViewShowsFromTheDraftFollowsTyping", // TNCODE_DESIGN_SNAPSHOTS
    "TypingLayoutTests/testTranscriptRowsHostNoSwiftUITextSelection", // TNCODE_DESIGN_SNAPSHOTS
    "TypingLayoutTests/testOpeningThreadsShowsTheirLastReplyAboveTheComposer", // TNCODE_DESIGN_SNAPSHOTS
    "TypingLayoutTests/testSwitchingBetweenLongShortAndDraftThreadsAlwaysShowsTheChat", // TNCODE_DESIGN_SNAPSHOTS
    "TypingLayoutTests/testResizingTheWindowKeepsBothTailAndScrolledHistoryInPlace", // TNCODE_DESIGN_SNAPSHOTS
    "TypingLayoutTests/testScrollingUpKeepsVisibleRowStableAndNonLiveScrollDetachesFromTail", // TNCODE_DESIGN_SNAPSHOTS
    "TypingLayoutTests/testSendingWhileReadingHistoryFollowsTheTurnUntilTheNextUserScroll", // TNCODE_DESIGN_SNAPSHOTS
    "TypingLayoutTests/testSideChatEnablesSendAndUpdatesTheSelectableReply", // TNCODE_DESIGN_SNAPSHOTS
    "TypingLayoutTests/testSideChatModelCommandOpensPickerWithoutSending", // TNCODE_DESIGN_SNAPSHOTS
    "TypingLayoutTests/testTheComposerGrowsAndShrinksWithItsLines", // TNCODE_DESIGN_SNAPSHOTS
    "TypingLayoutTests/testScrollingALongDraftRevealsBothEndsWithoutMovingTheCaretOrHistory", // TNCODE_DESIGN_SNAPSHOTS
    "TypingLayoutTests/testALongDraftScrollsAndKeepsItsPlaceWithoutTheKeyboard", // TNCODE_DESIGN_SNAPSHOTS
    "TypingLayoutTests/testAClickLandsOnTheLineAScrolledDraftShows", // TNCODE_DESIGN_SNAPSHOTS
    "WorkspacePerformanceTests/testMeasureWorkspaceUpdates", // scripts/measure-workspace-performance.mjs
    "SettingsPerformanceTests/testMeasureSettingsScroll", // scripts/measure-settings-performance.mjs
    "TranscriptRowCostTests/testMeasureRowCosts", // TNCODE_DESIGN_SNAPSHOTS
    "SettingsPixelAlignmentTests/testOpeningSettingsLeavesScrollViewsAndTheFocusedFieldOnWholePixels", // TNCODE_DESIGN_SNAPSHOTS
    "EnvironmentIdentificationTests/testRenderStageArtworkSnapshots", // TNCODE_STAGE_SNAPSHOTS
    "RemotePageSnapshotTests/testRenderRemotePages", // TNCODE_DESIGN_SNAPSHOTS
  ]);

  try {
    await run("Repository invariant checks", process.execPath, ["scripts/check-repo.mjs"]);
    for (const fixture of ["sidecar", "queued-sidecar", "conversation-fork"]) {
      await run(`Pi ${fixture} fixture`, process.execPath, [`scripts/verify-${fixture}.mjs`]);
    }
    const [tap] = await run("Pi logins, tool approvals and questions", process.execPath,
      ["--test", "--test-reporter=tap", ...sidecarTestFiles(sidecar).map(name => `Sidecar/${name}`)]);
    assert.match(tap, /^# pass [1-9]\d*$/m, "The Node test runner reported no passes.");
    assert.match(tap, /^# skipped 0$/m, "The Node test runner must report zero skips.");
    assert.match(tap, /^# todo 0$/m, "The Node test runner must report zero pending tests.");

    // The remote access page and its server: types, then the build, then the tests, which run the built page.
    const remoteTool = { cwd: remote, env: { ...environment, NO_COLOR: "1", PATH: `${dirname(process.execPath)}:${environment.PATH}` } };
    await run("Remote access: TypeScript", process.execPath, ["node_modules/typescript/bin/tsc", "--noEmit"], remoteTool);
    await run("Remote access: build", process.execPath, ["node_modules/vite/bin/vite.js", "build"], remoteTool);
    const [remoteTests] = await run("Remote access: tests", process.execPath,
      ["node_modules/vitest/vitest.mjs", "run", "--reporter=verbose"], remoteTool);
    assert.match(remoteTests, /Tests\s+[1-9]\d* passed \(\d+\)/, "The remote access tests reported no passes.");
    assert.doesNotMatch(remoteTests, /\bskipped\b|\btodo\b/, "The remote access tests must not skip.");

    const selectedCommit = join(root, "verify-selected-commit");
    await run("Build the selected commit verifier", "/usr/bin/swiftc",
      ["-module-cache-path", join(root, "module-cache"),
        "Sources/tncode/GitWorkspace.swift", "Sources/tncode/LoginShellEnvironment.swift",
        "scripts/verify-selected-commit.swift", "-o", selectedCommit]);
    await run("Selected commits in disposable checkouts", selectedCommit, []);
    await run("Typecheck the macOS AX driver", "/usr/bin/swiftc",
      ["-module-cache-path", join(root, "module-cache"), "-typecheck", "scripts/ax.swift"]);

    const [listing] = await run("Build and discover Swift tests", "/usr/bin/swift",
      ["test", "--disable-sandbox", "--only-use-versions-from-resolved-file", "list", "--disable-swift-testing"],
      { showStdout: false });
    const partitions = [[], []];
    for (const method of listing.trim().split("\n")) {
      assert.match(method, /^\w+\.\w+\/\w+$/, `Unrecognized XCTest in SwiftPM discovery: ${method}`);
      partitions[/\.(?:Git|PullRequest|Worktree)/.test(method) ? 0 : 1].push(method);
    }
    await withModelRoutingFixture(process.execPath, join(sidecar, "worker.mjs"), async fixture => {
      const results = await Promise.allSettled(partitions.map(async (methods, index) => {
        assert(methods.length, `XCTest partition ${index + 1} is empty.`);
        const classes = [...new Set(methods.map(method => method.split("/")[0]))];
        const home = mkdtempSync(join(root, "xctest-"));
        const group = index === 0 ? "Git, pull requests and worktrees" : "remaining suites";
        const streams = await run(`Swift tests: ${group} (${methods.length} cases)`, "/usr/bin/xcrun",
          ["xctest", "-XCTest", classes.join(","), join(workspace, ".build/debug/tncodePackageTests.xctest")],
          { env: {
            ...environment, ...fixture, HOME: home, TMPDIR: home, PI_CODING_AGENT_DIR: join(home, "pi-agent"),
            SWIFT_TESTING_ENABLED: "0",
            PATH: `${dirname(process.execPath)}:${environment.PATH}`,
            PI_PALETTE_NODE: process.execPath, PI_PALETTE_SIDECAR: sidecar,
          } });
        const log = streams.join("\n");
        const suite = Array.from(log.matchAll(/^Test Suite 'Selected tests' passed at .*\n\s*Executed (\d+) tests?\b/gm)).at(-1);
        assert.equal(Number(suite?.[1]), methods.length, "XCTest did not report the expected number of selected tests.");
        const completed = Array.from(log.matchAll(/^Test Case '-\[(\w+\.\w+) (\w+)\]' (?:passed|skipped)\b/gm),
          ([, suite, test]) => `${suite}/${test}`);
        assert.deepEqual(new Set(completed), new Set(methods), `Completed tests differ from discovery in partition ${index + 1}.`);
        return log;
      }));
      const log = results.map(result => {
        if (result.status === "rejected") throw result.reason;
        return result.value;
      }).join("\n");
      const reasons = new Map(Array.from(log.matchAll(/-\[tncodeTests\.(\w+) (\w+)\] : Test skipped - (.*)$/gm),
        ([, suite, test, reason]) => [`${suite}/${test}`, reason]));
      const skipped = Array.from(log.matchAll(/^Test Case '-\[tncodeTests\.(\w+) (\w+)\]' skipped\b/gm),
        ([, suite, test]) => `${suite}/${test}`);
      const unexpected = skipped.filter(test => reasons.get(test) !== desktopSkip && !optIn.has(test))
        .map(test => `${test}: ${reasons.get(test) ?? "no reason"}`);
      assert.deepEqual(unexpected, [], "Only tests that create AppKit windows may skip.");
      const passed = new Set(log.match(/^Test Case '.*' passed\b/gm)).size;
      const windowed = skipped.filter(test => reasons.get(test) === desktopSkip).length;
      console.log(`\n${passed} XCTest cases passed. ${windowed} window tests need a dedicated desktop.`);
    });
    console.log("\nHeadless verification passed. GUI checks require a separate run.");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
}

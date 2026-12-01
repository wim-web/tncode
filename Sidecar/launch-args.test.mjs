import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { test } from "node:test";
import { applyExtensionFlags, piLaunchOptions } from "./launch-args.mjs";

const { parseArgs } = await import("@earendil-works/pi-coding-agent");

function skill(dir, name) {
  mkdirSync(join(dir, name), { recursive: true });
  writeFileSync(join(dir, name, "SKILL.md"), `---\nname: ${name}\ndescription: ${name} skill\n---\nDo ${name}.\n`);
}

test("no Launch arguments leave Pi's defaults", () => {
  assert.deepEqual(piLaunchOptions(undefined, "/work", parseArgs),
    { projectTrustOverride: undefined, resources: {}, tools: {}, extensionFlags: new Map() });
});

test("Launch arguments become the options the pi command gives its session", () => {
  const options = piLaunchOptions([
    "--approve", "--skill", "skills/extra", "-e", "npm:pi-thing", "--prompt-template", "~/prompts",
    "--no-context-files", "--no-mcp", "--append-system-prompt", "Be brief.", "--tools", "read,grep",
    "-xt", "bash", "--plan", "--mode-name=fast",
  ], "/work/repo", parseArgs);
  assert.equal(options.projectTrustOverride, true);
  assert.deepEqual(options.resources, {
    additionalExtensionPaths: ["npm:pi-thing"],
    additionalSkillPaths: ["/work/repo/skills/extra"],
    additionalPromptTemplatePaths: [join(process.env.HOME, "prompts")],
    noContextFiles: true,
    disabledBuiltinExtensions: ["mcp"],
    appendSystemPrompt: ["Be brief."],
  });
  assert.deepEqual(options.tools, { tools: ["read", "grep"], excludeTools: ["bash"] });
  assert.deepEqual([...options.extensionFlags], [["plan", true], ["mode-name", "fast"]]);
  assert.equal(piLaunchOptions(["--no-approve", "-nbt"], "/work", parseArgs).projectTrustOverride, false);
  assert.deepEqual(piLaunchOptions(["-nbt"], "/work", parseArgs).tools, { noTools: "builtin" });
  assert.throws(() => piLaunchOptions(["-z"], "/work", parseArgs), /Pi launch arguments: Unknown option: -z/);
  assert.throws(() => piLaunchOptions(["hello"], "/work", parseArgs), /positional prompts/);
});

test("extension flags go to the extension that registered them", () => {
  const runtime = { flagValues: new Map() };
  const extensions = { runtime, extensions: [{ flags: new Map([["plan", { type: "boolean" }], ["mode", { type: "string" }]]) }] };
  applyExtensionFlags(extensions, new Map([["plan", "ignored"], ["mode", "fast"]]));
  assert.deepEqual([...runtime.flagValues], [["plan", true], ["mode", "fast"]]);
  assert.throws(() => applyExtensionFlags(extensions, new Map([["mode", true]])), /"--mode" requires a value/);
  assert.throws(() => applyExtensionFlags(extensions, new Map([["nope", true], ["gone", "x"]])),
    /Unknown options: --nope, --gone/);
});

async function openCommands(t, launchArgs) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "tncode-launch-args-")));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const home = join(root, "home");
  const piHome = join(home, ".pi", "agent");
  const repo = join(root, "repo");
  mkdirSync(piHome, { recursive: true });
  mkdirSync(join(repo, ".git"), { recursive: true });
  skill(join(home, ".claude", "skills"), "personal");
  skill(join(repo, ".agents", "skills"), "project-pi");
  skill(join(repo, ".claude", "skills"), "project-claude");
  skill(join(root, "extra"), "explicit");
  const child = spawn(process.execPath, [join(import.meta.dirname, "worker.mjs")], {
    cwd: repo,
    env: {
      HOME: home, PATH: "/usr/bin:/bin", PI_CODING_AGENT_DIR: join(root, "config"), TNCODE_PI_HOME: piHome,
      PI_OFFLINE: "1", PI_TELEMETRY: "0",
    },
    stdio: ["pipe", "pipe", "inherit"],
  });
  t.after(() => child.kill());
  child.stdin.write(JSON.stringify({
    type: "open", cwd: repo, sessionDir: join(root, "session"), threadID: randomUUID().toUpperCase(),
    toolPermission: "fullAccess", launchArgs,
    config: { provider: "local", endpoint: "http://127.0.0.1:9/v1", model: "fixture", contextWindow: 64_000 },
  }) + "\n");
  for await (const line of createInterface({ input: child.stdout })) {
    const event = JSON.parse(line);
    if (event.type === "fatal") return { error: event.error };
    if (event.type === "ready") {
      return { skills: event.commands.filter(({ source }) => source === "skill").map(({ name }) => name).sort() };
    }
  }
  assert.fail("The worker closed before it was ready.");
}

test("a session applies its instance's Launch arguments", { timeout: 30_000 }, async (t) => {
  assert.deepEqual(await openCommands(t), { skills: ["skill:personal"] });
  assert.deepEqual(await openCommands(t, ["--approve"]),
    { skills: ["skill:personal", "skill:project-claude", "skill:project-pi"] });
  assert.deepEqual(await openCommands(t, ["--approve", "--no-skills", "--skill", "../extra"]),
    { skills: ["skill:explicit"] });
  assert.deepEqual(await openCommands(t, ["--unknown-flag"]),
    { error: "Pi launch arguments: Unknown option: --unknown-flag" });
});

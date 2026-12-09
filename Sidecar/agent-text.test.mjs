import assert from "node:assert/strict";
import { chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { generateText } from "./agent-text.mjs";
import { commitMessageSchema } from "./commit-message.mjs";

// Fake CLIs that record how they were called: argv and stdin go to calls.json beside them.
function fakeCLI(folder, name, script) {
  const path = join(folder, name);
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, `#!${process.execPath}
const { appendFileSync, readFileSync, writeFileSync } = require("node:fs");
const args = process.argv.slice(2);
const input = readFileSync(0, "utf8");
appendFileSync(${JSON.stringify(join(folder, "calls.json"))}, JSON.stringify({ name: ${JSON.stringify(name)}, args, input, env: { CODEX_HOME: process.env.CODEX_HOME, CLAUDE_CONFIG_DIR: process.env.CLAUDE_CONFIG_DIR } }) + "\\n");
${script}
`);
  chmodSync(path, 0o755);
  return path;
}

function setup(t) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "tncode-text-")));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const bin = join(root, "bin");
  const home = join(root, "home");
  mkdirSync(bin);
  mkdirSync(join(home, ".codex"), { recursive: true });
  // The project folder: a program inside it never runs, so the fake CLIs live beside it.
  const project = join(root, "project");
  mkdirSync(project);
  const calls = () => readFileSync(join(bin, "calls.json"), "utf8").trim().split("\n").map((line) => JSON.parse(line));
  return { root: project, bin, home, calls, env: { HOME: home, PATH: "/usr/bin:/bin" } };
}

test("Codex writes the answer with codex exec: ephemeral, read-only, no plugins and none of the user's MCP servers", async (t) => {
  const { root, bin, home, calls, env } = setup(t);
  mkdirSync(join(home, "codex-home"));
  writeFileSync(join(home, "codex-home", "config.toml"),
    "[mcp_servers.docs]\nurl = \"https://example.com\"\n[mcp_servers.docs.env]\n");
  const codex = fakeCLI(bin, "codex", `
if (args[0] === "mcp") { process.stdout.write(JSON.stringify([{ name: "docs", enabled: true }, { name: "from_plugin", enabled: true }])); process.exit(0); }
writeFileSync(args[args.indexOf("--output-last-message") + 1], JSON.stringify({ subject: "Fix greeting", body: "" }));
`);
  const text = await generateText({
    provider: "codex", model: "gpt-test", effort: "off", cwd: root,
    runtime: { binaryPath: codex, home: join(home, "codex-home"), env },
    systemPrompt: "SYSTEM", prompt: "PATCH", schema: commitMessageSchema,
  });
  assert.deepEqual(JSON.parse(text), { subject: "Fix greeting", body: "" });
  const [list, run] = calls();
  assert.deepEqual(list.args, ["mcp", "list", "--json"]);
  assert.equal(run.env.CODEX_HOME, join(home, "codex-home"));
  assert.equal(run.input, "SYSTEM\n\nPATCH");
  const args = run.args;
  assert.equal(args[0], "exec");
  // Only servers its config.toml defines are named; plugin servers go with the plugins feature.
  assert.ok(args.includes('mcp_servers={"docs"={enabled=false}}'));
  assert.ok(!args.join(" ").includes("from_plugin"));
  for (const flag of ["--ephemeral", "--skip-git-repo-check", "features.plugins=false", "features.apps=false",
    "features.hooks=false", 'model_reasoning_effort="none"', "-"]) assert.ok(args.includes(flag), flag);
  assert.deepEqual(args.slice(args.indexOf("-s"), args.indexOf("-s") + 4), ["-s", "read-only", "--model", "gpt-test"]);
});

test("Codex's config.toml servers in CODEX_HOME are turned off by name", async (t) => {
  const { root, bin, home, calls, env } = setup(t);
  mkdirSync(join(home, "alt"));
  writeFileSync(join(home, "alt", "config.toml"), "[mcp_servers.\"docs.v2\"]\ncommand = \"x\"\n");
  const codex = fakeCLI(bin, "codex", `
if (args[0] === "mcp") { process.stdout.write(JSON.stringify([{ name: "docs.v2", enabled: true }])); process.exit(0); }
writeFileSync(args[args.indexOf("--output-last-message") + 1], "{}");
`);
  await generateText({ provider: "codex", model: "m", cwd: root, runtime: { binaryPath: codex, home: join(home, "alt"), env },
    systemPrompt: "S", prompt: "P", schema: commitMessageSchema, modelOptions: { serviceTier: "priority" } });
  assert.ok(calls()[1].args.includes('mcp_servers={"docs.v2"={enabled=false}}'));
  // The chosen speed goes along, as T3 Code's text generator sends it.
  assert.ok(calls()[1].args.includes('service_tier="priority"'));
});

test("a named Codex account writes with its own CODEX_HOME and refuses a missing home", async (t) => {
  const { root, bin, home, calls, env } = setup(t);
  const codex = fakeCLI(bin, "codex", `
if (args[0] === "mcp") { process.stdout.write("[]"); process.exit(0); }
writeFileSync(args[args.indexOf("--output-last-message") + 1], "{}");
`);
  const request = {
    provider: "codex:01e867cf-67d6-4aea-a2c7-e72db34071b4", model: "m", cwd: root,
    systemPrompt: "S", prompt: "P", schema: commitMessageSchema,
  };
  await assert.rejects(generateText({ ...request, runtime: { binaryPath: codex, env } }), /CODEX_HOME/);
  await generateText({ ...request, runtime: { binaryPath: codex, home: join(home, "work"), env } });
  assert.deepEqual(calls().map((call) => call.env.CODEX_HOME), [join(home, "work")]);
});

test("Claude writes the answer with claude -p, without tools or a saved session", async (t) => {
  const { root, bin, home, calls, env } = setup(t);
  const claude = fakeCLI(bin, "claude", `
process.stdout.write(JSON.stringify({ type: "result", is_error: false, structured_output: { subject: "Add tests", body: "- more" } }));
`);
  const text = await generateText({
    provider: "claude", model: "claude-test", effort: "low", cwd: root,
    runtime: { binaryPath: claude, home: join(home, "claude-home"), env },
    systemPrompt: "SYSTEM", prompt: "PATCH", schema: commitMessageSchema,
  });
  assert.deepEqual(JSON.parse(text), { subject: "Add tests", body: "- more" });
  const [run] = calls();
  assert.equal(run.input, "PATCH");
  assert.equal(run.env.CLAUDE_CONFIG_DIR, join(home, "claude-home"));
  const args = run.args;
  for (const flag of ["-p", "--no-session-persistence", "--strict-mcp-config", "--disable-slash-commands"]) {
    assert.ok(args.includes(flag), flag);
  }
  assert.equal(args[args.indexOf("--tools") + 1], "");
  assert.equal(args[args.indexOf("--permission-mode") + 1], "dontAsk");
  assert.equal(args[args.indexOf("--system-prompt") + 1], "SYSTEM");
  assert.equal(args[args.indexOf("--effort") + 1], "low");
  assert.deepEqual(JSON.parse(args[args.indexOf("--json-schema") + 1]), commitMessageSchema);
  assert.equal(args.includes("--settings"), false);
});

test("named Claude text generation uses the account's home and refuses a missing home", async (t) => {
  const { root, bin, home, calls, env } = setup(t);
  const claude = fakeCLI(bin, "node_modules/@anthropic-ai/claude-code/cli.js", `
const { CLAUDE_CONFIG_DIR, ANTHROPIC_API_KEY, CLAUDE_CODE_OAUTH_TOKEN, ANTHROPIC_BASE_URL } = process.env;
process.stdout.write(JSON.stringify({ type: "result", result: ANTHROPIC_API_KEY || CLAUDE_CODE_OAUTH_TOKEN ||
  ANTHROPIC_BASE_URL || CLAUDE_CONFIG_DIR }));
`);
  const request = {
    provider: "claude:01e867cf-67d6-4aea-a2c7-e72db34071b4", model: "claude-test", cwd: root,
    systemPrompt: "S", prompt: "P", schema: commitMessageSchema,
  };
  await assert.rejects(generateText({ ...request, runtime: { binaryPath: claude, env } }), /CLAUDE_CONFIG_DIR/);
  const wrapper = fakeCLI(bin, "claude", "throw new Error('wrapper should never start')");
  await assert.rejects(generateText({ ...request, runtime: { binaryPath: wrapper, home: "~/.claude-work", env } }),
    /Choose a Claude Code executable/);
  const inherited = {
    ...env, CLAUDE_CONFIG_DIR: "/default", ANTHROPIC_API_KEY: "shell-key",
    CLAUDE_CODE_OAUTH_TOKEN: "shell-oauth", ANTHROPIC_BASE_URL: "https://shell-gateway.example",
  };
  for (const profile of [".claude-work", ".claude-personal"]) {
    assert.equal(await generateText({
      ...request, runtime: { binaryPath: claude, home: `~/${profile}`, env: inherited },
    }), join(home, profile));
  }
  assert.deepEqual(calls().map(({ env }) => env.CLAUDE_CONFIG_DIR), [join(home, ".claude-work"), join(home, ".claude-personal")]);
});

test("Claude's chosen model options become its model id, effort and settings, Fast Mode only when on", async (t) => {
  const { root, bin, calls, env } = setup(t);
  const claude = fakeCLI(bin, "claude", `
process.stdout.write(JSON.stringify({ type: "result", is_error: false, result: "{}" }));
`);
  const write = (model, effort, modelOptions) => generateText({
    provider: "claude", model, effort, modelOptions, cwd: root, runtime: { binaryPath: claude, env },
    systemPrompt: "S", prompt: "P", schema: commitMessageSchema,
  });
  await write("claude-opus-4-6", "low", { fastMode: true, contextWindow: "1m" });
  await write("claude-opus-5-5", "off", { fastMode: false, ultracode: true });
  const [fast, plain] = calls().map(({ args }) => args);
  assert.equal(fast[fast.indexOf("--model") + 1], "claude-opus-4-6[1m]");
  assert.deepEqual(JSON.parse(fast[fast.indexOf("--settings") + 1]), { fastMode: true });
  // An effort the model does not list runs at its default.
  assert.equal(plain[plain.indexOf("--effort") + 1], "medium");
  assert.deepEqual(JSON.parse(plain[plain.indexOf("--settings") + 1]), { ultracode: true });
});

test("errors name the CLI's reason, and Copilot has no text generator", async (t) => {
  const { root, bin, env } = setup(t);
  const claude = fakeCLI(bin, "claude", `
process.stdout.write(JSON.stringify({ type: "result", is_error: true, result: "Not logged in" }));
`);
  await assert.rejects(generateText({ provider: "claude", model: "m", cwd: root, runtime: { binaryPath: claude, env },
    systemPrompt: "S", prompt: "P", schema: commitMessageSchema }), /Claude Code failed: Not logged in/);
  const codex = fakeCLI(bin, "codex", `
if (args[0] === "mcp") process.exit(0);
process.stderr.write("Error loading config.toml\\nmodel not found\\n"); process.exit(1);
`);
  await assert.rejects(generateText({ provider: "codex", model: "m", cwd: root, runtime: { binaryPath: codex, env },
    systemPrompt: "S", prompt: "P", schema: commitMessageSchema }), /Codex failed: model not found/);
  await assert.rejects(generateText({ provider: "copilot", model: "m", cwd: root, runtime: { env } }),
    /GitHub Copilot can’t write commit messages/);
});

// The fake OpenCode server answers a prompt with its text, and fails one that says FAIL.
function fakeOpenCode(t) {
  const { root, bin, home } = setup(t);
  const binaryPath = join(bin, "opencode");
  copyFileSync(join(import.meta.dirname, "fixtures/opencode-server.mjs"), binaryPath);
  chmodSync(binaryPath, 0o755);
  const log = join(bin, "requests.jsonl");
  const env = { HOME: home, PATH: `${dirname(process.execPath)}:/usr/bin:/bin`, FAKE_OPENCODE_LOG: log };
  const requests = () => existsSync(log) ? readFileSync(log, "utf8").trim().split("\n").map((line) => JSON.parse(line)) : [];
  return { root, runtime: { binaryPath, env }, requests };
}

test("OpenCode writes the answer in a session of its own that may use no tools, removed afterwards", async (t) => {
  const { root, runtime, requests } = fakeOpenCode(t);
  const text = await generateText({
    provider: "opencode", model: "openai/gpt-5.5", effort: "low", cwd: root, runtime,
    systemPrompt: "SYSTEM", prompt: "PATCH", schema: commitMessageSchema,
  });
  assert.equal(text, "Echo: SYSTEM\n\nPATCH");
  const created = requests().find(({ method, path }) => method === "POST" && path === "/api/session");
  assert.deepEqual(created.body, {
    title: "tncode text generation", location: { directory: root },
    model: { providerID: "openai", id: "gpt-5.5", variant: "low" },
    permissions: [{ action: "*", resource: "*", effect: "ask" }],
  });
  assert.equal(requests().filter(({ method, path }) => method === "DELETE" && /^\/api\/session\//.test(path)).length, 1);
  // The server it started is gone.
  const [{ pid }] = requests().filter((entry) => entry.pid);
  assert.throws(() => process.kill(pid, 0));

  await assert.rejects(generateText({
    provider: "opencode", model: "opencode/big-pickle", cwd: root, runtime, systemPrompt: "FAIL", prompt: "P", schema: commitMessageSchema,
  }), /The model provider failed the request \(HTTP 502\)\./);
  await assert.rejects(generateText({
    provider: "opencode", model: "big-pickle", cwd: root, runtime, systemPrompt: "S", prompt: "P", schema: commitMessageSchema,
  }), /must use the 'provider\/model' format/);
});

import assert from "node:assert/strict";
import { existsSync, mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { createInterface } from "node:readline";
import { test } from "node:test";
import { AgentError } from "./agent-exec.mjs";
import { compileClaudeSelection } from "./claude-models.mjs";
import {
  activityLabel, modelList, open, parseLaunchArguments, readLimits, resultError, spawnClaudeCode, status,
} from "./claude-agent.mjs";
import { fakeClaudeSdk, reply, result, toolUse } from "./fixtures/claude-fake-sdk.mjs";
import { assertPublishedStatus } from "./fixtures/agent-status.mjs";

const png = Buffer.from("89504e470d0a1a0a0000000d49484452", "hex").toString("base64");
const mcp = { name: "tncode", type: "http", url: "http://127.0.0.1:4100/mcp", headers: { Authorization: "Bearer secret" } };
const program = { path: "/opt/claude/bin/claude", folders: ["/opt/claude/bin"] };

function folder(t) {
  const path = realpathSync(mkdtempSync(join(tmpdir(), "tncode-claude-")));
  t.after(() => rmSync(path, { recursive: true, force: true }));
  return path;
}

function fakeHost({ approve = async () => true, ask = async () => ({ status: "cancelled" }) } = {}) {
  const host = { saved: [], notices: [], approvals: [], questions: [] };
  host.saveSession = (id) => host.saved.push(id);
  host.notice = (level, text) => host.notices.push([level, text]);
  host.approve = async (request) => {
    host.approvals.push(request);
    return approve(request);
  };
  host.ask = async (questions, signal) => {
    host.questions.push(questions);
    return ask(questions, signal);
  };
  return host;
}

async function openClaude(t, sdk, options = {}) {
  const home = options.home ?? folder(t);
  const host = options.host ?? fakeHost();
  const session = await open({
    cwd: options.cwd ?? home,
    model: "claude-opus-5-5",
    effort: "high",
    permission: "supervised",
    mcp,
    ...options,
    runtime: {
      env: {
        HOME: home, PATH: "/usr/bin:/bin", CLAUDECODE: "1", CLAUDE_CODE_SESSION_ID: "parent", CLAUDE_PID: "1",
        CLAUDE_CODE_ENTRYPOINT: "cli", TNCODE_SECRET: "x", ANTHROPIC_API_KEY: "kept",
      },
      ...options.runtime,
    },
    host,
  }, { query: sdk.query, resolveSettings: sdk.resolveSettings, findAgent: () => program });
  return { session, host, home };
}

// Answers every prompt with its first word and ends the native turn.
const echoWords = (record, message) => {
  const text = typeof message.message.content === "string" ? message.message.content : "with images";
  record.emit(...reply(message.uuid, text.split(" ")[0]), result(message.uuid));
};

const turnOf = (session, text, extra = {}) => session.turn({ text, images: [], signal: new AbortController().signal, ...extra });

test("each permission mode starts Claude Code with T3 Code's SDK options and tncode's MCP server", async (t) => {
  const modes = [
    ["supervised", "default"], ["autoAcceptEdits", "acceptEdits"], ["auto", "auto"], ["fullAccess", "bypassPermissions"],
  ];
  for (const [permission, mode] of modes) {
    const sdk = fakeClaudeSdk({ onPrompt: echoWords });
    const { session, host, home } = await openClaude(t, sdk, { permission });
    assert.deepEqual(await turnOf(session, "hello there"), { text: "hello" });
    const [{ options, mcp: servers }] = sdk.queries;
    assert.equal(options.permissionMode, mode);
    assert.equal(options.allowDangerouslySkipPermissions, mode === "bypassPermissions" ? true : undefined);
    assert.equal(typeof options.canUseTool, "function");
    assert.equal(options.pathToClaudeCodeExecutable, program.path);
    assert.equal(options.cwd, home);
    assert.equal(options.model, "claude-opus-5-5");
    assert.equal(options.effort, "high");
    assert.equal(options.includePartialMessages, true);
    assert.deepEqual(options.systemPrompt, { type: "preset", preset: "claude_code" });
    assert.deepEqual(options.tools, { type: "preset", preset: "claude_code" });
    assert.deepEqual(options.settingSources, ["user", "project", "local"]);
    assert.deepEqual(options.allowedTools, ["mcp__tncode__*"]);
    // The bearer token reaches Claude Code only through setMcpServers, never in its arguments or environment.
    assert.equal(options.mcpServers, undefined);
    assert.deepEqual(servers, { tncode: { type: "http", url: mcp.url, headers: mcp.headers, timeout: 65 * 60_000 } });
    assert.equal(JSON.stringify(options.env).includes("secret"), false);
    assert.equal(options.sessionId, host.saved[0]);
    assert.equal(options.resume, undefined);
    assert.equal(options.env.HOME, home);
    assert.equal(options.env.ANTHROPIC_API_KEY, "kept");
    assert.equal(options.env.PATH, "/usr/bin:/bin:/opt/claude/bin");
    const hidden = [
      "CLAUDECODE", "CLAUDE_CODE_SESSION_ID", "CLAUDE_PID", "CLAUDE_CODE_ENTRYPOINT", "TNCODE_SECRET", "CLAUDE_CONFIG_DIR",
    ];
    for (const name of hidden) {
      assert.equal(name in options.env, false, name);
    }
    assert.deepEqual(host.notices, []);
    await session.close();
    assert.equal(sdk.queries[0].closed, true);
  }
});

test("Full access runs as Auto, or Supervised, with a notice when Claude's settings disable bypass permissions", async (t) => {
  for (const [settings, mode] of [
    [{ permissions: { disableBypassPermissionsMode: "disable" } }, "auto"],
    [{ permissions: { disableBypassPermissionsMode: "disable" }, disableAutoMode: "disable" }, "default"],
  ]) {
    const sdk = fakeClaudeSdk({
      settings,
      onPrompt: async (record, message) => {
        record.decision = await record.options.canUseTool("Bash", { command: "ls" },
          { signal: new AbortController().signal, toolUseID: "t" });
        record.emit(result(message.uuid));
      },
    });
    const { session, host } = await openClaude(t, sdk, { permission: "fullAccess", host: fakeHost({ approve: async () => false }) });
    await turnOf(session, "one");
    await turnOf(session, "two");
    assert.equal(sdk.queries[0].options.permissionMode, mode);
    assert.equal(sdk.queries[0].options.allowDangerouslySkipPermissions, undefined);
    assert.deepEqual(host.notices, [["warning",
      "tncode could not confirm Claude bypass permissions here, so Full access is running with approval checks."]]);
    // Claude's own review no longer stands in for the user.
    assert.deepEqual(host.approvals.map(({ details }) => details), ["ls", "ls"]);
    assert.equal(sdk.queries[0].decision.message, "User declined tool execution.");
    await session.close();
  }
});

test("efforts, Claude's home and launch arguments become SDK options", async (t) => {
  const home = folder(t);
  writeFileSync(join(home, "extra.md"), "Be brief.\n");
  const sdk = fakeClaudeSdk({ onPrompt: echoWords });
  const { session } = await openClaude(t, sdk, {
    home,
    effort: "off",
    runtime: {
      home: "~/.claude_personal",
      launchArgs: `--chrome --append-system-prompt "--also this" --append-system-prompt-file ~/extra.md ` +
        `--add-dir ../a ../b --plugin-dir ./plugin --max-budget-usd 3 --settings '{"model":"x"}' --permission-mode acceptEdits`,
    },
  });
  await turnOf(session, "hi");
  const { options } = sdk.queries[0];
  // An effort the model does not list runs at the model's default, as in T3 Code.
  assert.equal(options.effort, "medium");
  assert.equal(options.env.CLAUDE_CONFIG_DIR, join(home, ".claude_personal"));
  assert.equal(options.permissionMode, "acceptEdits");
  assert.deepEqual(options.extraArgs, { chrome: null, "max-budget-usd": "3" });
  assert.deepEqual(options.systemPrompt, { type: "preset", preset: "claude_code", append: "Be brief.\n\n--also this" });
  assert.deepEqual(options.additionalDirectories, [resolve(home, "../a"), resolve(home, "../b")]);
  assert.deepEqual(options.plugins, [{ type: "local", path: join(home, "plugin") }]);
  // The model's options join the --settings launch argument; Fast Mode stays off unless chosen.
  assert.deepEqual(options.settings, { model: "x", fastMode: false });
  await session.close();

  const broken = fakeClaudeSdk({ onPrompt: echoWords });
  const { session: failing, home: brokenHome } = await openClaude(t, broken, { runtime: { launchArgs: "--settings missing.json" } });
  assert.deepEqual(await turnOf(failing, "hi"), {
    text: "",
    error: `Claude could not read the --settings launch argument at ${join(brokenHome, "missing.json")} as a JSON object. ` +
      "Fix it in the Claude launch arguments, then send the message again.",
  });
  assert.equal(broken.queries.length, 0);
  await failing.close();

  assert.deepEqual(parseLaunchArguments("--a=1 --b -- --c"), { flags: { a: "1", b: null }, directories: [], plugins: [] });
});

test("Supervised and Auto-accept edits ask on tncode's card, Auto leaves it to Claude, Full access asks if Claude does", async (t) => {
  const decide = (record, calls) => async (_, message) => {
    const signal = new AbortController().signal;
    const decisions = [];
    for (const [name, input, extra] of calls) {
      decisions.push(await record().options.canUseTool(name, input, { signal, toolUseID: name, ...extra }));
    }
    record().decisions = decisions;
    record().emit(result(message.uuid));
  };
  for (const permission of ["supervised", "autoAcceptEdits"]) {
    let sdk;
    let answer = true;
    sdk = fakeClaudeSdk({
      onPrompt: decide(() => sdk.queries[0], [
        ["Bash", { command: "rm -rf build" }, { title: "Claude wants to run a command" }],
        ["Write", { file_path: "/tmp/x.txt", content: "x" }],
      ]),
    });
    const host = fakeHost({ approve: async () => { const value = answer; answer = false; return value; } });
    const { session } = await openClaude(t, sdk, { permission, host });
    await turnOf(session, "go");
    assert.deepEqual(host.approvals, [
      { tool: "Bash", details: "rm -rf build", title: "Claude wants to run a command" },
      { tool: "Write", details: "/tmp/x.txt" },
    ]);
    assert.deepEqual(sdk.queries[0].decisions, [
      { behavior: "allow", updatedInput: { command: "rm -rf build" }, toolUseID: "Bash", decisionClassification: "user_temporary" },
      { behavior: "deny", message: "User declined tool execution.", toolUseID: "Write", decisionClassification: "user_reject" },
    ]);
    await session.close();
  }

  let auto;
  auto = fakeClaudeSdk({ onPrompt: decide(() => auto.queries[0], [["Bash", { command: "make" }]]) });
  const autoHost = fakeHost();
  const { session: autoSession } = await openClaude(t, auto, { permission: "auto", host: autoHost });
  await turnOf(autoSession, "go");
  assert.deepEqual(auto.queries[0].decisions, [{ behavior: "allow", updatedInput: { command: "make" }, toolUseID: "Bash" }]);
  assert.deepEqual(autoHost.approvals, []);
  await autoSession.close();

  let full;
  full = fakeClaudeSdk({
    onPrompt: decide(() => full.queries[0], [
      ["Bash", { command: "curl example.com" }, { matchedAskRule: { source: "userSettings", toolName: "Bash" } }],
      ["Bash", { command: "rm -rf /" }, { decisionReason: "Dangerous rm -rf / detected" }],
    ]),
  });
  const fullHost = fakeHost();
  const { session: fullSession } = await openClaude(t, full, { permission: "fullAccess", host: fullHost });
  await turnOf(fullSession, "go");
  assert.deepEqual(fullHost.approvals, [{ tool: "Bash", details: "curl example.com" }]);
  assert.deepEqual(full.queries[0].decisions.map(({ behavior }) => behavior), ["allow", "deny"]);
  await fullSession.close();
});

test("Full access rejects commands Claude Code's removal check stops, without a card", async (t) => {
  let sdk;
  sdk = fakeClaudeSdk({
    onPrompt: async (record, message) => {
      record.emit({ type: "system", subtype: "init", permissionMode: "bypassPermissions", user_message_uuid: message.uuid });
      await new Promise((resolve) => setTimeout(resolve, 10));
      record.decision = await record.options.canUseTool("Bash", { command: "rm -rf ~" },
        { signal: new AbortController().signal, toolUseID: "t1",
          decisionReason: "\u001b[1mDangerous rm\u001b[0m of the home folder" });
      record.emit(result(message.uuid));
    },
  });
  const host = fakeHost();
  const { session } = await openClaude(t, sdk, { permission: "fullAccess", host });
  await turnOf(session, "clean up");
  assert.equal(sdk.queries[0].decision.behavior, "deny");
  assert.match(sdk.queries[0].decision.message,
    /^Claude Code's removal safety check denied this command; the user did not reject it\./);
  assert.match(sdk.queries[0].decision.message, /Warning: Dangerous rm of the home folder$/);
  assert.deepEqual(host.approvals, []);
  await session.close();
});

test("AskUserQuestion shows tncode's question card in every mode and answers with the chosen labels", async (t) => {
  const questions = [
    { question: "Which colors?", header: "Colors", multiSelect: true,
      options: [{ label: "Red", description: "Warm" }, { label: "Blue", description: "" }] },
    { question: "Name it", header: "", options: [] },
  ];
  for (const [permission, answer, expected] of [
    ["fullAccess",
      { status: "answered", answers: [{ questionID: "1", selected: ["Red", "Blue"] }, { questionID: "2", text: "Ada" }] },
      { behavior: "allow", toolUseID: "q",
        updatedInput: { questions, answers: { "Which colors?": "Red, Blue", "Name it": "Ada" } } }],
    ["supervised", { status: "declined" }, { behavior: "deny", message: "The user declined to answer.", toolUseID: "q" }],
    ["auto", { status: "cancelled" },
      { behavior: "deny", message: "User cancelled tool execution.", interrupt: true, toolUseID: "q" }],
  ]) {
    const sdk = fakeClaudeSdk({
      onPrompt: async (record, message) => {
        record.decision = await record.options.canUseTool("AskUserQuestion", { questions },
          { signal: new AbortController().signal, toolUseID: "q" });
        record.emit(result(message.uuid));
      },
    });
    const host = fakeHost({ ask: async () => answer });
    const { session } = await openClaude(t, sdk, { permission, host });
    await turnOf(session, "ask");
    assert.deepEqual(host.questions, [[
      { header: "Colors", prompt: "Which colors?", multiSelect: true,
        options: [{ label: "Red", description: "Warm" }, { label: "Blue" }] },
      { header: "Question 2", prompt: "Name it", options: [], multiSelect: false },
    ]]);
    assert.deepEqual(sdk.queries[0].decision, expected);
    assert.deepEqual(host.approvals, []);
    await session.close();
  }
});

test("a tool request whose signal aborts, or that comes outside a turn, is denied", async (t) => {
  const sdk = fakeClaudeSdk({
    onPrompt: async (record, message) => {
      const controller = new AbortController();
      const pending = record.options.canUseTool("Bash", { command: "sleep 1" }, { signal: controller.signal, toolUseID: "t" });
      controller.abort();
      record.decision = await pending;
      record.emit(result(message.uuid));
    },
  });
  const slowApproval = () => new Promise((resolve) => setTimeout(() => resolve(true), 20));
  const { session } = await openClaude(t, sdk, { host: fakeHost({ approve: slowApproval }) });
  await turnOf(session, "go");
  assert.deepEqual(sdk.queries[0].decision,
    { behavior: "deny", message: "User cancelled tool execution.", interrupt: true, toolUseID: "t",
      decisionClassification: "user_reject" });
  assert.deepEqual(await sdk.queries[0].options.canUseTool("Bash", {}, { signal: new AbortController().signal, toolUseID: "late" }),
    { behavior: "deny", message: "tncode has no active turn for this tool request.", toolUseID: "late" });
  await session.close();
});

test("top-level replies stream as text, tool calls show as activity, and errors end the turn", async (t) => {
  const sdk = fakeClaudeSdk({
    onPrompt: (record, message) => {
      const uuid = message.uuid;
      if (message.message.content === "fail") {
        record.emit(
          { type: "system", subtype: "api_retry", attempt: 1, max_retries: 10, retry_delay_ms: 500, error_status: 529,
            error: "overloaded" },
          { type: "assistant", error: "overloaded",
            message: { id: "synthetic", content: [{ type: "text", text: "API Error: overloaded" }] },
            parent_tool_use_id: null, user_message_uuid: uuid },
          result(uuid, { is_error: true, result: "API Error: overloaded", api_error_status: 529 }));
        return;
      }
      record.emit(
        ...reply(uuid, "Hello world"),
        toolUse(uuid, ["Bash", { command: "npm test\nnpm run lint" }], ["Edit", { file_path: "/w/a.js" }],
          ["mcp__tncode__read_thread", { threadID: "x" }], ["WebFetch", { url: "https://example.com" }], ["TodoWrite", {}]),
        // A subagent's words are not the reply.
        ...reply(uuid, "Subagent notes", { parent: "tool_9" }),
        // Output for another prompt, such as a background task's turn, is not this turn's.
        ...reply("other-prompt", "Elsewhere"),
        ...reply(uuid, "Done."),
        result(uuid, { result: "Done." }),
      );
    },
  });
  const { session, host } = await openClaude(t, sdk);
  const texts = [];
  const activity = [];
  const done = await turnOf(session, "work", { onText: (text) => texts.push(text), onActivity: (label) => activity.push(label) });
  assert.deepEqual(done, { text: "Hello world\n\nDone." });
  assert.deepEqual(texts, ["Hello ", "Hello world", "Hello world\n\nDon", "Hello world\n\nDone."]);
  assert.deepEqual(activity, ["npm test", "/w/a.js", "tncode/read_thread", "https://example.com", "TodoWrite"]);

  assert.deepEqual(await turnOf(session, "fail"), { text: "", error: "Claude API is overloaded (529). Try again shortly." });
  assert.deepEqual(host.notices, [["warning", "Claude API overloaded. Retrying (attempt 1 of 10)."]]);
  await session.close();
});

test("a new thread names its session and saves it at once; a saved one is resumed, or replaced when Claude lost it", async (t) => {
  const sdk = fakeClaudeSdk({ onPrompt: echoWords });
  const { session, host } = await openClaude(t, sdk);
  assert.equal(host.saved.length, 1);
  assert.match(host.saved[0], /^[0-9a-f-]{36}$/);
  await turnOf(session, "first");
  await turnOf(session, "second");
  assert.equal(sdk.queries.length, 1);
  assert.equal(sdk.queries[0].options.sessionId, host.saved[0]);
  await session.close();

  const resumed = fakeClaudeSdk({ onPrompt: echoWords });
  const { session: again, host: againHost } = await openClaude(t, resumed, { session: "11111111-2222-3333-4444-555555555555" });
  await turnOf(again, "more");
  assert.deepEqual(againHost.saved, []);
  assert.equal(resumed.queries[0].options.resume, "11111111-2222-3333-4444-555555555555");
  assert.equal(resumed.queries[0].options.sessionId, undefined);
  await again.close();

  const gone = fakeClaudeSdk({
    onPrompt: echoWords,
    init: (record) => {
      if (!record.options.resume) return {};
      const error = `No conversation found with session ID: ${record.options.resume}`;
      record.emit({ type: "result", subtype: "error_during_execution", is_error: true, errors: [error] });
      record.fail(new Error(`Claude Code returned an error result: ${error}`));
      throw new Error(`Claude Code returned an error result: ${error}`);
    },
  });
  const { session: lost, host: lostHost } = await openClaude(t, gone, { session: "11111111-2222-3333-4444-555555555555" });
  assert.deepEqual(await turnOf(lost, "hello"), { text: "hello" });
  assert.equal(gone.queries.length, 2);
  assert.equal(gone.queries[0].closed, true);
  assert.equal(gone.queries[1].options.sessionId, lostHost.saved[0]);
  assert.notEqual(lostHost.saved[0], "11111111-2222-3333-4444-555555555555");
  assert.deepEqual(lostHost.notices,
    [["warning", "Claude could not find this thread’s earlier conversation, so it started a new one."]]);
  await lost.close();
});

test("a Claude Code that cannot start fails the turn with what it reported", async (t) => {
  const sdk = fakeClaudeSdk({
    init: (record) => {
      record.fail(new Error("Claude Code returned an error result: There's an issue with the selected model."));
      throw new Error("Claude Code returned an error result: There's an issue with the selected model.");
    },
  });
  const { session } = await openClaude(t, sdk);
  assert.deepEqual(await turnOf(session, "hi"),
    { text: "", error: "Claude Code could not start: There's an issue with the selected model." });
  await session.close();

  // One that exits before it answers start-up does not wait for the start-up deadline.
  const exits = fakeClaudeSdk({
    init: (record) => {
      record.end();
      return new Promise(() => {});
    },
  });
  const { session: gone } = await openClaude(t, exits);
  assert.deepEqual(await turnOf(gone, "hi"), { text: "", error: "Claude Code could not start." });
  await gone.close();
});

test("Stop interrupts Claude, keeps the reply so far and resumes the conversation in the next turn", async (t) => {
  const sdk = fakeClaudeSdk({
    onPrompt: (record, message) => {
      if (message.priority === "next") return;
      if (message.message.content === "long") record.emit(...reply(message.uuid, "Partial answer"));
      else echoWords(record, message);
    },
  });
  const { session, host } = await openClaude(t, sdk);
  const controller = new AbortController();
  let partial;
  const seen = new Promise((resolve) => { partial = resolve; });
  const pending = session.turn({
    text: "long", images: [], signal: controller.signal,
    onText: (text) => { if (text === "Partial answer") partial(); },
  });
  await seen;
  assert.equal(await session.steer({ text: "and this" }), true);
  controller.abort();
  assert.deepEqual(await pending, { text: "Partial answer" });
  assert.equal(sdk.queries[0].interrupts, 1);
  assert.equal(sdk.queries[0].closed, true);
  assert.deepEqual(host.notices, [["warning", "Claude did not confirm reading your steer before Stop. It may not have been " +
    'delivered. Resend it if needed: "and this"']]);
  assert.equal(await session.steer({ text: "late" }), false);

  assert.deepEqual(await turnOf(session, "next"), { text: "next" });
  assert.equal(sdk.queries.length, 2);
  assert.equal(sdk.queries[1].options.resume, host.saved[0]);
  await session.close();
});

test("a steer joins the running turn, which lasts until Claude has answered it", async (t) => {
  const sdk = fakeClaudeSdk({
    onPrompt: (record, message) => {
      if (message.priority === "next") return;
      record.emit(...reply(message.uuid, "First."));
      record.nextPrompt().then((steer) => {
        // Claude ends its turn before it reads the steer, then answers the steer as its next turn.
        record.emit(result(message.uuid), ...reply(steer.uuid, "Steered."), result(steer.uuid));
      });
    },
  });
  const { session } = await openClaude(t, sdk);
  assert.equal(await session.steer({ text: "too early" }), false);
  let first;
  const started = new Promise((resolve) => { first = resolve; });
  const pending = session.turn({ text: "go", images: [], signal: new AbortController().signal, onText: () => first() });
  await started;
  assert.equal(await session.steer({ text: "also this", images: [{ mimeType: "image/png", data: png }] }), true);
  assert.deepEqual(await pending, { text: "First.\n\nSteered." });
  const steer = sdk.queries[0].prompts[1];
  assert.equal(steer.priority, "next");
  assert.match(steer.uuid, /^[0-9a-f-]{36}$/);
  assert.deepEqual(steer.message.content, [
    { type: "image", source: { type: "base64", media_type: "image/png", data: png } },
    { type: "text", text: "also this" },
  ]);
  await session.close();
});

test("images go before the text as base64 blocks", async (t) => {
  const sdk = fakeClaudeSdk({ onPrompt: echoWords });
  const { session } = await openClaude(t, sdk);
  assert.equal(session.supportsImages, true);
  await turnOf(session, "look", { images: [{ mimeType: "image/jpeg", data: "/9j/4AAQ" }, { mimeType: "image/png", data: png }] });
  await turnOf(session, "plain");
  const [withImages, plain] = sdk.queries[0].prompts;
  assert.deepEqual(withImages.message, {
    role: "user",
    content: [
      { type: "image", source: { type: "base64", media_type: "image/jpeg", data: "/9j/4AAQ" } },
      { type: "image", source: { type: "base64", media_type: "image/png", data: png } },
      { type: "text", text: "look" },
    ],
  });
  assert.equal(withImages.parent_tool_use_id, null);
  assert.deepEqual(plain.message, { role: "user", content: "plain" });
  await session.close();
});

test("Claude Code's skills are listed for the folder, and a $skill the user typed runs as /skill", async (t) => {
  const home = folder(t);
  const skill = join(home, ".claude", "skills", "deploy", "SKILL.md");
  mkdirSync(dirname(skill), { recursive: true });
  writeFileSync(skill, "---\ndescription: Ship it\n---\nDeploy.\n");
  const sdk = fakeClaudeSdk({ onPrompt: (record, message) => record.emit(...reply(message.uuid, "Done."), result(message.uuid)) });
  const { session } = await openClaude(t, sdk, { home });
  assert.deepEqual(session.skills.map(({ name, scope, description }) => [name, scope, description]),
    [["deploy", "user", "Ship it"]]);
  // A side chat's context before the user's words names no skill.
  await turnOf(session, "Context $deploy\n\nplease $deploy now", { mentions: { from: 17, to: 35 } });
  await turnOf(session, "no skill here");
  const [withSkill, plain] = sdk.queries[0].prompts;
  assert.deepEqual(withSkill.message.content, [
    { type: "text", text: "Context $deploy\n\nplease /deploy now" },
    { type: "text", text: "/deploy now" },
  ]);
  assert.equal(plain.message.content, "no skill here");
  await session.close();
});

test("status reads the account and models from a Claude Code that is never given a prompt", async (t) => {
  const home = folder(t);
  const runtime = { env: { HOME: home, PATH: "/usr/bin:/bin" } };
  const reported = [
    { value: "default", resolvedModel: "claude-opus-5-5", displayName: "Default (recommended)" },
    { value: "opus", resolvedModel: "claude-opus-5-5", displayName: "Opus 5.5", supportsEffort: true,
      supportedEffortLevels: ["low"] },
    { value: "claude-next-1", displayName: "Next 1", supportsEffort: true, supportedEffortLevels: ["low", "max", "ultra"] },
  ];
  const account = { email: "ada@example.com", subscriptionType: "max", tokenSource: "claude.ai" };
  const sdk = fakeClaudeSdk({ init: { account, models: reported } });
  const seams = { query: sdk.query, findAgent: () => program, programVersion: () => "2.1.332" };
  const ready = await status({ runtime, cwd: home }, seams);
  assert.equal(ready.installed, true);
  assert.equal(ready.version, "2.1.332");
  assert.equal(ready.auth, "authenticated");
  assert.equal(ready.authLabel, "Claude Max Subscription");
  assert.equal(ready.supportsLimits, true);
  assert.equal(ready.email, "ada@example.com");
  assert.equal(ready.error, undefined);
  assert.deepEqual(ready.models[0],
    { id: "claude-opus-5-5", name: "Claude Opus 5.5", efforts: ["low", "medium", "high", "xhigh", "max"],
      defaultEffort: "medium", isDefault: true, options: [
        { id: "ultracode", label: "Ultracode", type: "boolean" },
        { id: "fastMode", label: "Fast Mode", type: "boolean" },
      ] });
  assert.deepEqual(ready.models.find(({ id }) => id === "claude-sonnet-4-6").options, [{
    id: "contextWindow", label: "Context Window", type: "select",
    options: [{ id: "200k", label: "200k" }, { id: "1m", label: "1M" }], currentValue: "200k",
  }]);
  assert.deepEqual(ready.models.find(({ id }) => id === "claude-haiku-4-5"), {
    id: "claude-haiku-4-5", name: "Claude Haiku 4.5", isLegacy: true,
    options: [{ id: "thinking", label: "Thinking", type: "boolean", currentValue: true }],
  });
  assert.deepEqual(ready.models.at(-1), { id: "claude-next-1", name: "Next 1", efforts: ["low", "max"] });
  assert.equal(ready.models.filter(({ isDefault }) => isDefault).length, 1);
  assertPublishedStatus("claude", {
    binaryPath: program.path,
    env: {
      ...runtime.env,
      TNCODE_TEST_AGENT_STATUS: join(import.meta.dirname, "fixtures/claude-fake-sdk.mjs"),
      CLAUDE_FIXTURE_INIT: JSON.stringify({ account, models: reported }),
      CLAUDE_FIXTURE_VERSION: ready.version,
    },
  }, ready);

  const [probe] = sdk.queries;
  assert.deepEqual(probe.prompts, []);
  assert.equal(probe.closed, true);
  assert.equal(probe.options.persistSession, false);
  assert.equal(probe.options.pathToClaudeCodeExecutable, program.path);
  assert.deepEqual(probe.options.settings, { disableAllHooks: true });
  assert.deepEqual(probe.options.settingSources, ["user", "project", "local"]);
  assert.deepEqual(probe.options.mcpServers, {});
  assert.deepEqual(probe.options.allowedTools, []);
  const managedMcp = existsSync("/Library/Application Support/ClaudeCode/managed-mcp.json");
  assert.equal(probe.options.strictMcpConfig, managedMcp ? undefined : true);
  assert.equal(probe.options.env.ENABLE_CLAUDEAI_MCP_SERVERS, "false");
  assert.equal(probe.options.cwd, home);
  assert.equal(probe.options.abortController.signal.aborted, true);

  const apiKey = fakeClaudeSdk({ init: { account: { tokenSource: "none", apiKeySource: "ANTHROPIC_API_KEY" }, models: [] } });
  assert.equal((await status({ runtime }, { ...seams, query: apiKey.query })).authLabel, "Claude API Key");

  const signedOut = fakeClaudeSdk({ init: { account: { tokenSource: "none", apiKeySource: "none" }, models: [] } });
  const out = await status({ runtime }, { ...seams, query: signedOut.query });
  assert.deepEqual([out.installed, out.auth, out.error],
    [true, "unauthenticated", "Claude Code is not authenticated. Run `claude auth login` and try again."]);

  const older = await status({ runtime }, { ...seams, query: signedOut.query, programVersion: () => "2.1.290" });
  assert.equal(older.models.some(({ id }) => id === "claude-fable-5-2"), false);
  assert.equal(older.models.some(({ id }) => id === "claude-haiku-5-5"), false);
  assert.equal(older.models.some(({ id }) => id === "claude-opus-5-5"), true);

  const missing = await status({ runtime }, {
    ...seams, findAgent: () => { throw new AgentError("not_installed", "Claude Agent CLI was not found."); },
  });
  assert.deepEqual([missing.installed, missing.auth, missing.error],
    [false, "unknown", "Claude Agent CLI (`claude`) was not found on PATH."]);

  const broken = await status({ runtime }, { ...seams, programVersion: () => undefined });
  assert.deepEqual([broken.installed, broken.error], [true, "Claude Agent CLI is installed but failed to run."]);

  const failing = fakeClaudeSdk({ init: () => { throw new Error("exited"); } });
  const unknown = await status({ runtime }, { ...seams, query: failing.query });
  assert.deepEqual([unknown.auth, unknown.error], ["unknown", "Claude Agent CLI failed while checking account status."]);
  assert.equal(failing.queries[0].closed, true);
});

test("limits read the subscription windows from the configured CLI without a prompt or transcript scan", async (t) => {
  const home = folder(t);
  const runtime = { binaryPath: program.path, home: "~/other", env: { HOME: home },
    launchArgs: `--settings '{"env":{"ACCOUNT":"other"},"disableAllHooks":false}' --mcp-config unused.json` };
  const sdk = fakeClaudeSdk({
    init: { account: { apiProvider: "firstParty", tokenSource: "claude.ai", subscriptionType: "max" } },
    usage: {
      subscription_type: "max", rate_limits_available: true, rate_limits: {
        five_hour: { utilization: 0, resets_at: "2026-11-30T17:00:00Z" },
        seven_day: { utilization: 60, resets_at: null },
        seven_day_sonnet: { utilization: 12.5, resets_at: null },
      },
    },
  });
  const limits = await readLimits({ runtime, cwd: home }, { query: sdk.query, findAgent(name, options) {
    assert.equal(name, "claude");
    assert.equal(options.binaryPath, program.path);
    return program;
  } });
  assert.deepEqual(limits, { plan: "max", windows: [
    { id: "five_hour", kind: "session", usedPercent: 0, resetsAt: "2026-11-30T17:00:00.000Z", windowMinutes: 300 },
    { id: "seven_day", kind: "weekly", usedPercent: 60, windowMinutes: 10080 },
    { id: "seven_day_sonnet", kind: "weekly", usedPercent: 12.5, windowMinutes: 10080, model: "Sonnet" },
  ] });
  const [probe] = sdk.queries;
  assert.deepEqual(probe.usageOptions, { skipBehaviors: true });
  assert.deepEqual(probe.prompts, []);
  assert.equal(probe.closed, true);
  assert.equal(probe.options.persistSession, false);
  assert.equal(probe.options.pathToClaudeCodeExecutable, program.path);
  assert.equal(probe.options.env.CLAUDE_CONFIG_DIR, join(home, "other"));
  assert.deepEqual(probe.options.settings, { env: { ACCOUNT: "other" }, disableAllHooks: true });
  assert.deepEqual(probe.options.mcpServers, {});
  assert.equal(probe.options.extraArgs, undefined);
});

test("status and limits agree on accounts without subscription limits", async (t) => {
  const home = folder(t);
  const subscriber = { tokenSource: "claude.ai", subscriptionType: "max" };
  for (const [account, args, error] of [
    [{ tokenSource: "none" }, "", "signed_out"],
    [{ ...subscriber, apiKeySource: "ANTHROPIC_API_KEY" }, "", "unavailable"],
    [{ ...subscriber, tokenSource: "ANTHROPIC_AUTH_TOKEN" }, "", "unavailable"],
    [{ ...subscriber, apiProvider: "bedrock" }, "", "unavailable"],
    [{ ...subscriber, apiProvider: "gateway" }, "", "unavailable"],
    [{}, "", "unavailable"],
    [subscriber, `--settings '{"env":{"ANTHROPIC_BASE_URL":"https://example.org"}}'`, "unavailable"],
  ]) {
    const runtime = { env: { HOME: home }, launchArgs: args };
    const sdk = fakeClaudeSdk({ init: { account } });
    const seams = { query: sdk.query, findAgent: () => program, programVersion: () => "2.1.332" };
    assert.ok(!(await status({ runtime }, seams)).supportsLimits);
    assert.deepEqual(await readLimits({ runtime }, seams), { error });
    assert.ok(sdk.queries.every((probe) => probe.closed && !probe.usageOptions && !probe.prompts.length));
  }
});

test("an unsupported usage request or missing limits closes the query and reports unavailable", async (t) => {
  const runtime = { env: { HOME: folder(t) } };
  for (const usage of [
    () => { throw new Error("unknown control request"); },
    { rate_limits_available: false, rate_limits: null },
    { rate_limits_available: true, rate_limits: null },
  ]) {
    const sdk = fakeClaudeSdk({ init: { account: { tokenSource: "claude.ai" } }, usage });
    assert.deepEqual(await readLimits({ runtime }, { query: sdk.query, findAgent: () => program }), { error: "unavailable" });
    const [probe] = sdk.queries;
    assert.equal(probe.closed, true);
    assert.deepEqual(probe.prompts, []);
    assert.deepEqual(probe.usageOptions, { skipBehaviors: true });
  }
});

test("result errors, activity labels and models read like T3 Code's", () => {
  assert.equal(resultError(result("u")), undefined);
  assert.equal(resultError({ type: "result", subtype: "error_max_turns", errors: ["[ede_diagnostic] x", "Reached maximum turns"] }),
    "Reached maximum turns");
  assert.equal(resultError(result("u", { is_error: true, result: "Invalid API key · Please run /login" })),
    "Invalid API key · Please run /login");
  assert.equal(resultError(result("u", { terminal_reason: "prompt_too_long" })),
    "Claude stopped: the prompt exceeds the model's context window. Run /compact or start a new thread.");
  assert.equal(resultError(result("u", { is_error: true, api_error_status: 429 })),
    "Claude API rate limit reached. Try again later.");
  assert.equal(activityLabel("Grep", { pattern: "TODO" }), "TODO");
  assert.equal(activityLabel("Bash", { command: "x".repeat(300) }).length, 200);
  assert.equal(modelList().filter(({ isLegacy }) => !isLegacy).map(({ id }) => id).join(),
    "claude-opus-5-5,claude-sonnet-5-5,claude-fable-5-2,claude-haiku-5-5");
});

test("the chosen options become the model id, effort and settings Claude Code takes, as in T3 Code", async (t) => {
  assert.deepEqual(compileClaudeSelection({ model: "claude-opus-5-5", effort: "xhigh",
    modelOptions: { fastMode: true, ultracode: true, contextWindow: "1m", thinking: false } }),
  { model: "claude-opus-5-5", effort: "xhigh", settings: { fastMode: true, ultracode: true } });
  // The 1M context window is a model suffix; efforts some models take as another level are sent as that level.
  assert.deepEqual(compileClaudeSelection({ model: "claude-opus-4-6", effort: "max", modelOptions: {} }),
    { model: "claude-opus-4-6[1m]", effort: "max", settings: { fastMode: false } });
  assert.deepEqual(compileClaudeSelection({ model: "sonnet-4.6", effort: "max", modelOptions: { contextWindow: "1m" } }),
    { model: "claude-sonnet-4-6[1m]", effort: "high", settings: {} });
  assert.equal(compileClaudeSelection({ model: "claude-opus-4-7", effort: "xhigh" }).effort, "max");
  assert.deepEqual(compileClaudeSelection({ model: "claude-haiku-4-5", effort: "high", modelOptions: { thinking: false } }),
    { model: "claude-haiku-4-5", settings: { alwaysThinkingEnabled: false } });
  // A model outside the catalog keeps its own effort and gets no settings.
  assert.deepEqual(compileClaudeSelection({ model: "claude-next-1", effort: "low", modelOptions: { fastMode: true } }),
    { model: "claude-next-1", effort: "low", settings: {} });

  const sdk = fakeClaudeSdk({ onPrompt: echoWords });
  const { session } = await openClaude(t, sdk, { model: "claude-opus-4-6", modelOptions: { fastMode: true, contextWindow: "200k" } });
  await turnOf(session, "hi");
  assert.equal(sdk.queries[0].options.model, "claude-opus-4-6");
  assert.deepEqual(sdk.queries[0].options.settings, { fastMode: true });
  await session.close();
});

test("Claude Code runs in its own process group, which ends with it", async (t) => {
  const child = spawnClaudeCode({ command: "/bin/sh", args: ["-c", "sleep 30 & echo $!; wait"], env: { PATH: "/usr/bin:/bin" } });
  const line = await new Promise((resolveLine) => createInterface({ input: child.stdout }).once("line", resolveLine));
  const pid = Number(line);
  assert.ok(pid > 0);
  t.after(() => { try { process.kill(pid, "SIGKILL"); } catch { /* gone */ } });
  child.kill("SIGTERM");
  await child.exited;
  // The orphaned sleep is reaped by launchd shortly after it is killed.
  const alive = () => { try { process.kill(pid, 0); return true; } catch { return false; } };
  for (let wait = 0; wait < 40 && alive(); wait += 1) await new Promise((resolveWait) => setTimeout(resolveWait, 50));
  assert.equal(alive(), false);
});

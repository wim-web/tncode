import assert from "node:assert/strict";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { createInterface } from "node:readline";
import { test } from "node:test";
import { AgentError } from "./agent-exec.mjs";
import { agentMessagesFile, agentThreadFile, openAgentTranscript } from "./agent-transcript.mjs";
import { chatInstructions } from "./chat-instructions.mjs";
import { compileClaudeSelection } from "./claude-models.mjs";
import {
  activityLabel, claudeAutoCompactThreshold, claudeAutoCompactWindow, claudeBackgroundTasks, claudeContextTokens,
  claudeLocalSettingsDirectory, claudePromptCacheTtlMs, claudeTaskOutputRoot, forkClaudeSession, isCompactionCommand,
  locateClaudeTaskOutput, modelList, open, parseLaunchArguments, readLimits, resultError, resumeCompaction, spawnClaudeCode,
  status,
} from "./claude-agent.mjs";
import { fakeClaudeSdk, reply, result, toolUse } from "./fixtures/claude-fake-sdk.mjs";
import { assertPublishedStatus } from "./fixtures/agent-status.mjs";

const png = Buffer.from("89504e470d0a1a0a0000000d49484452", "hex").toString("base64");
const mcp = [
  { name: "tncode_threads", type: "http", url: "http://127.0.0.1:4100/mcp", headers: { Authorization: "Bearer secret" } },
  { name: "tncode_visualize", type: "http", url: "http://127.0.0.1:4101/mcp", headers: { Authorization: "Bearer other" } },
];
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
  }, { query: sdk.query, resolveSettings: sdk.resolveSettings, findAgent: () => program,
    ...(options.clock && { now: options.clock }), ...(options.locateTaskOutput && { locateTaskOutput: options.locateTaskOutput }),
    ...(options.forkSession && { forkSession: options.forkSession }) });
  return { session, host, home };
}

// Answers every prompt with its first word and ends the native turn.
const echoWords = (record, message) => {
  const text = typeof message.message.content === "string" ? message.message.content : "with images";
  record.emit(...reply(message.uuid, text.split(" ")[0]), result(message.uuid));
};

const turnOf = (session, text, extra = {}) => session.turn({ text, images: [], signal: new AbortController().signal, ...extra });
const notFound = "Claude Code could not find this conversation to resume. Send the message again to continue in a new " +
  "Claude session with this thread's history.";

test("each permission mode starts Claude Code with T3 Code's SDK options and tncode's MCP servers", async (t) => {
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
    // Claude Code's own system prompt, then what tncode adds, as the Claude desktop app's Code tab adds its own.
    assert.deepEqual(options.systemPrompt, { type: "preset", preset: "claude_code", append: chatInstructions });
    assert.deepEqual(options.tools, { type: "preset", preset: "claude_code" });
    assert.deepEqual(options.settingSources, ["user", "project", "local"]);
    assert.deepEqual(options.allowedTools, ["mcp__tncode_threads__*", "mcp__tncode_visualize__*"]);
    // The bearer token reaches Claude Code only through setMcpServers, never in its arguments or environment.
    assert.equal(options.mcpServers, undefined);
    assert.deepEqual(servers, {
      tncode_threads: { type: "http", url: mcp[0].url, headers: mcp[0].headers, timeout: 65 * 60_000 },
      tncode_visualize: { type: "http", url: mcp[1].url, headers: mcp[1].headers, timeout: 65 * 60_000 },
    });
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
  assert.deepEqual(options.systemPrompt,
    { type: "preset", preset: "claude_code", append: `Be brief.\n\n--also this\n\n${chatInstructions}` });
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

test("Claude sends remaining approval requests to tncode in every mode", async (t) => {
  const decide = (record, calls) => async (_, message) => {
    const signal = new AbortController().signal;
    const decisions = [];
    for (const [name, input, extra] of calls) {
      decisions.push(await record().options.canUseTool(name, input, { signal, toolUseID: name, ...extra }));
    }
    record().decisions = decisions;
    record().emit(result(message.uuid));
  };
  for (const [permission, mode] of [["supervised", "default"], ["autoAcceptEdits", "acceptEdits"], ["auto", "auto"]]) {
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
    assert.equal(sdk.queries[0].options.permissionMode, mode);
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
          ["mcp__tncode_threads__read_thread", { threadId: "x" }], ["WebFetch", { url: "https://example.com" }], ["TodoWrite", {}]),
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
  assert.deepEqual(activity, ["npm test", "/w/a.js", "tncode_threads/read_thread", "https://example.com", "TodoWrite"]);

  assert.deepEqual(await turnOf(session, "fail"), { text: "", error: "Claude API is overloaded (529). Try again shortly." });
  assert.deepEqual(host.notices, [["warning", "Claude API overloaded. Retrying (attempt 1 of 10)."]]);
  await session.close();
});

test("background builds keep the Claude turn open for completion replies and approvals", async (t) => {
  const origin = (runId) => ({ kind: "task-notification", runId });
  const sdk = fakeClaudeSdk({
    async onPrompt(record, message) {
      if (message.message.content !== "build") {
        record.emit(toolUse(message.uuid, ["Bash", { command: "echo continue" }]), {
          type: "system", subtype: "task_started", task_type: "local_bash", tool_use_id: "tool_0", run_id: "foreground-run",
          is_backgrounded: false,
        });
        return echoWords(record, message);
      }
      const started = (id) => ({
        type: "system", subtype: "task_started", task_id: id, run_id: id + "-run", task_type: "local_bash",
        tool_use_id: id === "build" ? "tool_0" : "tool_1",
        is_backgrounded: id === "build",
      });
      const completed = (id) => ({
        type: "system", subtype: "task_notification", task_id: id, run_id: id + "-run", status: "completed",
      });
      record.emit(toolUse(message.uuid, ["Bash", { command: "build" }], ["Bash", { command: "verify" }]),
        started("build"), started("verify"), completed("build"),
        { type: "system", subtype: "task_updated", run_id: "verify-run", patch: { is_backgrounded: true } },
        ...reply(message.uuid, "Waiting for builds."), result(message.uuid), ...reply(undefined, "Other task"),
        toolUse(undefined, ["Bash", { command: "unrelated" }]), { ...started("build"), run_id: "unrelated-shell" },
        result([], { origin: origin("unrelated"), result: "Other task" }));
      await new Promise(setImmediate);
      record.emit(result([], { origin: origin("build-run"), result: "Build completed." }));
      await new Promise(setImmediate);
      record.emit(completed("verify"));
      await new Promise(setImmediate);
      record.approval = await record.options.canUseTool("Bash", { command: "cat build.log" }, {
        signal: new AbortController().signal, toolUseID: "read-build-result",
      });
      record.emit(result([], { origin: origin("verify-run"), result: "Build verified." }));
    },
  });
  const { session, host } = await openClaude(t, sdk, { permission: "auto" });
  t.after(() => session.close());
  assert.deepEqual(await turnOf(session, "build"), { text: "Waiting for builds.\n\nBuild completed.\n\nBuild verified." });
  assert.equal(sdk.queries[0].approval.behavior, "allow");
  assert.deepEqual(host.approvals.map(({ details }) => details), ["cat build.log"]);
  assert.deepEqual(await turnOf(session, "continue now"), { text: "continue" });
});

test("Claude continues the parent reply when its background agents finish", async (t) => {
  const started = (taskId, toolUseId, fields) => ({
    type: "system", subtype: "task_started", task_type: "local_agent", task_id: taskId, run_id: taskId + "-run",
    tool_use_id: toolUseId, is_backgrounded: true, ...fields,
  });
  const completed = (taskId) => ({
    type: "system", subtype: "task_notification", task_id: taskId, run_id: taskId + "-run", status: "completed",
    summary: "Child report.",
  });
  const requesting = { type: "system", subtype: "status", status: "requesting" };
  const answered = (taskId, text) => result([], {
    origin: { kind: "task-notification", producer: "session-task", runId: taskId + "-run" }, result: text,
  });
  const sdk = fakeClaudeSdk({
    async onPrompt(record, message) {
      const agent = ["Agent", { description: "Investigate" }];
      record.emit(toolUse(message.uuid, agent, agent, agent, agent, agent),
        started("first", "tool_0"), started("second", "tool_1"),
        started("foreground", "tool_2", { is_backgrounded: false }),
        started("nested", "tool_3", { parent_task_id: "first" }), started("ambient", "tool_4", { ambient: true }),
        result(message.uuid, { result: "Waiting." }));
      await new Promise(setImmediate);
      record.emit(...reply(undefined, "First child's words.", { parent: "tool_0" }),
        completed("unrelated"), requesting, ...reply(undefined, "Other reply."), answered("unrelated", "Other reply."),
        completed("first"), requesting, toolUse(undefined, agent), started("follow-up", "tool_0"));
      await new Promise(setImmediate);
      record.followUp = await record.options.canUseTool("Read", { file_path: "/follow-up" }, {
        agentID: "follow-up", signal: new AbortController().signal, toolUseID: "read-more",
      });
      record.emit(answered("first", "First checked."));
      record.emit(completed("second"), requesting);
      await new Promise(setImmediate);
      record.decision = await record.options.canUseTool("Read", { file_path: "/result" }, {
        signal: new AbortController().signal, toolUseID: "read-result",
      });
      record.emit(answered("second", "Second checked."), completed("follow-up"), requesting,
        answered("follow-up", "All checked."));
    },
  });
  const { session } = await openClaude(t, sdk);
  t.after(() => session.close());
  const updates = [];
  assert.deepEqual(await turnOf(session, "delegate", { onText: (text) => updates.push(text) }), {
    text: "Waiting.\n\nFirst checked.\n\nSecond checked.\n\nAll checked.",
  });
  assert.deepEqual(updates.map((text) => text.split("\n\n").at(-1)), ["Waiting.", "First checked.", "Second checked.", "All checked."]);
  assert.equal(sdk.queries[0].decision.behavior, "allow");
  assert.equal(sdk.queries[0].followUp.behavior, "allow");
  assert.equal(sdk.queries[0].prompts.length, 1);
});

test("only the active background agent can request approval while the parent waits", async (t) => {
  const sdk = fakeClaudeSdk({
    async onPrompt(record, message) {
      record.emit(toolUse(message.uuid, ["Agent", { description: "Edit" }]),
        { type: "system", subtype: "task_started", task_type: "local_agent", task_id: "editor", run_id: "run",
          tool_use_id: "tool_0", is_backgrounded: true }, result(message.uuid, { result: "Waiting." }));
      await new Promise(setImmediate);
      const ask = (agentID) => record.options.canUseTool("Write", { file_path: "/" + agentID }, {
        agentID, toolUseID: "write-" + agentID, signal: new AbortController().signal,
      });
      record.unrelated = await ask("other");
      record.editor = await ask("editor");
      record.emit({ type: "system", subtype: "task_notification", task_id: "editor", run_id: "run", status: "completed" },
        result([], { origin: { kind: "task-notification", runId: "run" }, result: "Done." }));
    },
  });
  const { session, host } = await openClaude(t, sdk, { host: fakeHost({ approve: async () => false }) });
  t.after(() => session.close());
  await turnOf(session, "edit");
  assert.equal(host.approvals.length, 1);
  assert.equal(sdk.queries[0].unrelated.behavior, "deny");
  assert.equal(sdk.queries[0].editor.decisionClassification, "user_reject");
});

test("Claude publishes the parent's response to a peer message from its background agent", async (t) => {
  const sdk = fakeClaudeSdk({
    onPrompt(record, message) {
      const peer = (senderTaskId, text) => result([], { origin: { kind: "peer", senderTaskId }, result: text });
      record.emit(toolUse(message.uuid, ["Agent", { description: "Investigate" }]),
        { type: "system", subtype: "task_started", task_id: "child", run_id: "child-run", task_type: "local_agent",
          tool_use_id: "tool_0", is_backgrounded: true },
        result(message.uuid, { result: "Waiting." }), peer("other-child", "Other peer."), peer("child", "Update received."),
        { type: "system", subtype: "task_notification", task_id: "child", run_id: "child-run", status: "completed" },
        { type: "system", subtype: "status", status: "requesting" }, peer("child", "Report reviewed."));
    },
  });
  const { session } = await openClaude(t, sdk, { permission: "auto" });
  t.after(() => session.close());
  assert.deepEqual(await turnOf(session, "delegate"), { text: "Waiting.\n\nUpdate received.\n\nReport reviewed." });
});

test("Claude's background shells and monitors reach the app while they run, as T3 Code's pending background tasks", async (t) => {
  const sdk = fakeClaudeSdk({
    async onPrompt(record, message) {
      record.emit(
        toolUse(message.uuid, ["Bash", { command: "npm run build", description: "Build the app" }],
          ["Monitor", { command: "tail -f server.log" }]),
        // The list comes before the task's own start, and leaves out housekeeping and subagents.
        { type: "system", subtype: "background_tasks_changed", session_id: "s-1", tasks: [
          { task_id: "build", task_type: "local_bash", description: "Build the app" },
          { task_id: "watcher", task_type: "local_bash", description: "watch", ambient: true },
          { task_id: "agent", task_type: "local_agent", description: "Explore" },
        ] },
        { type: "system", subtype: "task_started", task_id: "build", run_id: "build-run", task_type: "local_bash",
          tool_use_id: "tool_0", description: "Build the app", is_backgrounded: true, session_id: "s-1" },
        { type: "system", subtype: "task_started", task_id: "monitor", run_id: "monitor-run", task_type: "local_bash",
          tool_use_id: "tool_1", description: "", is_backgrounded: true, session_id: "s-1" },
        ...reply(message.uuid, "Building."), result(message.uuid));
      await new Promise(setImmediate);
      record.emit({ type: "system", subtype: "task_notification", task_id: "build", run_id: "build-run", status: "completed" },
        { type: "system", subtype: "background_tasks_changed", tasks: [{ task_id: "monitor", task_type: "local_bash", description: "" }] });
      await new Promise(setImmediate);
      record.emit(result([], { origin: { kind: "task-notification", runId: "build-run" }, result: "Built." }));
    },
  });
  const host = Object.assign(fakeHost(), { background: [] });
  host.backgroundTasks = (tasks) => host.background.push(tasks);
  // Claude Code writes the build's output where T3 Code tails it; the monitor's file is not there yet.
  const located = [];
  const locateTaskOutput = (session, id) => {
    located.push([session, id]);
    return id === "build" ? `/tmp/claude-501/project/${session}/tasks/build.output` : undefined;
  };
  const { session } = await openClaude(t, sdk, { host, clock: () => 1_000, locateTaskOutput });
  assert.deepEqual(await turnOf(session, "build"), { text: "Building.\n\nBuilt." });
  const build = { id: "build", kind: "command", label: "Build the app", startedAt: 1_000, command: "npm run build",
    outputFile: "/tmp/claude-501/project/s-1/tasks/build.output" };
  const monitor = { id: "monitor", kind: "monitor", label: "tail -f server.log", startedAt: 1_000,
    command: "tail -f server.log" };
  assert.deepEqual(located.find(([, id]) => id === "monitor"), ["s-1", "monitor"]);
  // The list names the build before its start says which command it runs.
  const { command, ...listed } = build;
  assert.equal(command, "npm run build");
  assert.deepEqual(host.background, [[listed], [build], [build, monitor], [monitor]]);
  // They end with Claude Code's process.
  await session.close();
  assert.deepEqual(host.background.at(-1), []);
});

test("a background shell's output file is looked for again until Claude Code has written it, as T3 Code does", () => {
  const reports = [];
  const timers = [];
  let written = false;
  const tasks = claudeBackgroundTasks((list) => reports.push(list), {
    clock: () => 5, attempts: 3,
    locateOutput: (session, id) => written ? `/tmp/claude-501/p/${session}/tasks/${id}.output` : undefined,
    schedule: (run) => timers.push(run) && timers.length, cancel: () => timers.push("cancelled"),
  });
  tasks.receive({ type: "assistant", message: { content: [{ type: "tool_use", id: "tool_0", name: "Bash",
    input: { command: "npm test" } }] } });
  tasks.receive({ type: "system", subtype: "task_started", task_id: "t1", task_type: "local_bash", tool_use_id: "tool_0",
    is_backgrounded: true, session_id: "s" });
  assert.deepEqual(reports, [[{ id: "t1", kind: "command", label: "npm test", startedAt: 5, command: "npm test" }]]);
  assert.equal(timers.length, 1);
  written = true;
  timers.shift()();
  assert.deepEqual(reports.at(-1), [{ id: "t1", kind: "command", label: "npm test", startedAt: 5, command: "npm test",
    outputFile: "/tmp/claude-501/p/s/tasks/t1.output" }]);
  assert.equal(timers.length, 0, "a found file is not looked for again");

  // A file that never comes is looked for `attempts` times, then left out.
  written = false;
  tasks.receive({ type: "system", subtype: "task_started", task_id: "t2", task_type: "local_bash", is_backgrounded: true });
  while (typeof timers[0] === "function") timers.shift()();
  assert.equal(timers.length, 0);
  assert.equal(reports.at(-1).find((task) => task.id === "t2").outputFile, undefined);
  tasks.receive({ type: "system", subtype: "task_started", task_id: "t3", task_type: "local_bash", is_backgrounded: true });
  tasks.clear();
  assert.equal(timers.length, 2);
  assert.equal(timers[1], "cancelled", "the process ended: its shells are not looked for any more");
  assert.deepEqual(reports.at(-1), []);
});

test("Claude's task output is found under its per-user temp root, in the session's tasks folder", (t) => {
  const root = folder(t);
  mkdirSync(join(root, "-Users-me-project", "s-1", "tasks"), { recursive: true });
  writeFileSync(join(root, "-Users-me-project", "s-1", "tasks", "b1.output"), "built\n");
  assert.equal(locateClaudeTaskOutput(root, "s-1", "b1"), join(root, "-Users-me-project", "s-1", "tasks", "b1.output"));
  assert.equal(locateClaudeTaskOutput(root, "s-1", "missing"), undefined);
  assert.equal(locateClaudeTaskOutput(root, "..", "b1"), undefined);
  assert.equal(locateClaudeTaskOutput(root, "s-1", "../b1"), undefined);
  assert.equal(locateClaudeTaskOutput(join(root, "absent"), "s-1", "b1"), undefined);
  const uid = process.getuid();
  assert.equal(claudeTaskOutputRoot({}, "/work", "darwin"), `/tmp/claude-${uid}`);
  assert.equal(claudeTaskOutputRoot({ TMPDIR: "/var/t" }, "/work", "linux"), `/var/t/claude-${uid}`);
  assert.equal(claudeTaskOutputRoot({ CLAUDE_CODE_TMPDIR: " cache ", TMPDIR: "/var/t" }, "/work", "darwin"),
    `/work/cache/claude-${uid}`);
});

test("Stop on background work stops each shell while a turn runs, and closes Claude Code between turns", async (t) => {
  let sessionRef;
  let duringTurn;
  const sdk = fakeClaudeSdk({
    async onPrompt(record, message) {
      if (message.message.content === "watch") {
        record.emit(toolUse(message.uuid, ["Monitor", { command: "tail -f server.log" }]),
          { type: "system", subtype: "task_started", task_id: "m1", task_type: "local_bash", tool_use_id: "tool_0",
            is_backgrounded: true, session_id: "s-1" });
        await new Promise((resolve) => setTimeout(resolve, 20));
        duringTurn = await sessionRef.stopBackgroundWork();
        record.emit({ type: "system", subtype: "task_notification", task_id: "m1", status: "killed" },
          ...reply(message.uuid, "Watching."), result(message.uuid));
      } else {
        record.emit(...reply(message.uuid, "Again."), result(message.uuid));
      }
    },
  });
  const host = Object.assign(fakeHost(), { background: [] });
  host.backgroundTasks = (tasks) => host.background.push(tasks);
  const { session } = await openClaude(t, sdk, { host });
  sessionRef = session;
  t.after(() => session.close());
  assert.deepEqual(await turnOf(session, "watch"), { text: "Watching." });
  assert.equal(duringTurn, true, "a running turn's background work can be stopped alone");
  assert.deepEqual(sdk.queries[0].stoppedTasks, ["m1"]);
  assert.equal(sdk.queries.length, 1, "the turn's process was not closed");
  assert.deepEqual(host.background.at(-1), []);
  assert.equal(await session.stopBackgroundWork(), true);
  assert.equal(sdk.queries[0].closed, true);
  assert.deepEqual(host.background.at(-1), []);
  assert.deepEqual(await turnOf(session, "again"), { text: "Again." });
  assert.equal(sdk.queries.length, 2);
  assert.equal(sdk.queries[1].options.resume, sdk.queries[0].options.sessionId ?? sdk.queries[0].options.resume);
});

// Recorded from Claude Code 2.1.337: a command that finishes between tool rounds reaches the model with the next
// request ("requesting") and never gets a task-notification result of its own.
test("a background command Claude read while still working does not keep the turn open", async (t) => {
  const origin = (runId) => ({ kind: "task-notification", runId });
  const requesting = (uuid) => ({ type: "system", subtype: "status", status: "requesting",
    ...(uuid && { user_message_uuids: [uuid] }) });
  const started = (id, backgrounded = true) => ({
    type: "system", subtype: "task_started", task_type: "local_bash", tool_use_id: "tool_0", run_id: id + "-run",
    is_backgrounded: backgrounded,
  });
  const completed = (id) => ({ type: "system", subtype: "task_notification", run_id: id + "-run", status: "completed" });
  const sdk = fakeClaudeSdk({
    async onPrompt(record, message) {
      const uuid = message.uuid;
      if (message.message.content === "test") {
        // The check ends while Claude sleeps in the foreground; the next request carries its notification.
        record.emit(requesting(uuid), toolUse(uuid, ["Bash", { command: "check" }]), started("check"),
          requesting(uuid), toolUse(uuid, ["Bash", { command: "sleep 8" }]), completed("check"),
          started("sleep", false), completed("sleep"), requesting(uuid), ...reply(uuid, "OK"), result(uuid));
        return;
      }
      // The build's notification turn starts a verify that ends before that turn's next request.
      record.emit(requesting(uuid), toolUse(uuid, ["Bash", { command: "build" }]), started("build"),
        requesting(uuid), ...reply(uuid, "Waiting for the build."), result(uuid));
      await new Promise(setImmediate);
      record.emit(completed("build"), requesting(), toolUse(undefined, ["Bash", { command: "verify" }]), started("verify"),
        requesting(), toolUse(undefined, ["Bash", { command: "sleep 8" }]), completed("verify"),
        started("sleep", false), completed("sleep"), requesting(),
        result([], { origin: origin("build-run"), result: "Build verified." }));
    },
  });
  const { session } = await openClaude(t, sdk, { permission: "auto" });
  t.after(() => session.close());
  assert.deepEqual(await turnOf(session, "test"), { text: "OK" });
  assert.deepEqual(await turnOf(session, "build"), { text: "Waiting for the build.\n\nBuild verified." });
});

test("Stop can interrupt Claude after its foreground reply while a shell is still running", async (t) => {
  const foreground = Promise.withResolvers();
  const sdk = fakeClaudeSdk({
    async onPrompt(record, message) {
      record.emit(toolUse(message.uuid, ["Bash", { command: "build" }]), {
        type: "system", subtype: "task_started", task_type: "local_bash", tool_use_id: "tool_0", run_id: "build-run",
        is_backgrounded: true,
      }, result(message.uuid, { result: "Waiting for the build." }));
      await new Promise(setImmediate);
      foreground.resolve();
    },
  });
  const { session } = await openClaude(t, sdk);
  t.after(() => session.close());
  const controller = new AbortController();
  const pending = turnOf(session, "build", { signal: controller.signal });
  await foreground.promise;
  controller.abort();
  assert.deepEqual(await pending, { text: "Waiting for the build." });
  assert.equal(sdk.queries[0].interrupts, 1);
  assert.equal(sdk.queries[0].closed, true);
});

test("Claude's subagents become child threads with their own frames, and Stop on one stops its task", async (t) => {
  const sdk = fakeClaudeSdk({
    onPrompt: (record, message) => {
      const uuid = message.uuid;
      if (message.message.content !== "delegate") return;
      record.emit(
        toolUse(uuid, ["Agent", { description: "Explore", prompt: "Map the repo", model: "inherit" }]),
        { type: "system", subtype: "task_started", task_id: "task-1", tool_use_id: "tool_0", description: "Explore the repo",
          prompt: "Map the repo", task_type: "local_agent", uuid: "s1", session_id: "s" },
        { type: "system", subtype: "task_started", task_id: "bash-1", description: "npm run dev", task_type: "local_bash",
          uuid: "s2", session_id: "s" },
        ...reply(uuid, "Child words", { parent: "tool_0" }),
        { type: "system", subtype: "task_progress", task_id: "task-1", tool_use_id: "tool_0", description: "Reading README.md",
          usage: { total_tokens: 1, tool_uses: 1, duration_ms: 1 }, uuid: "s3", session_id: "s" },
        { type: "user", parent_tool_use_id: null, uuid: "u1", session_id: "s",
          message: { role: "user", content: [{ type: "tool_result", tool_use_id: "tool_0",
            content: [{ type: "text", text: "Mapped.\nagentId: a1 (use SendMessage with to: 'a1' to continue)\n<usage>x</usage>" }] }] } },
        ...reply(uuid, "Parent reply"),
        result(uuid, { result: "Parent reply" }),
      );
    },
  });
  const host = fakeHost();
  host.states = [];
  host.messages = [];
  host.subagent = (state) => host.states.push(state);
  host.subagentMessage = (message) => host.messages.push(message);
  host.subagentActivity = () => {};
  const { session } = await openClaude(t, sdk, { host });
  assert.deepEqual(await turnOf(session, "delegate"), { text: "Parent reply" });
  assert.equal(sdk.queries[0].options.forwardSubagentText, true);
  assert.deepEqual(host.states.map(({ nativeId, status, model, progress, result: text }) => [nativeId, status, model, progress, text]), [
    ["task-1", "running", "claude-opus-5-5", undefined, undefined],
    ["task-1", "running", "claude-opus-5-5", "Reading README.md", undefined],
    ["task-1", "completed", "claude-opus-5-5", "Reading README.md", "Mapped."],
  ]);
  // The child's own words are its message; the parent's reply leaves them out.
  assert.deepEqual(host.messages.map(({ id, role, text }) => [id.replace(/^message:msg_\d+$/, "message"), role, text]), [
    ["prompt:0", "user", "Map the repo"], ["message", "assistant", "Child words"], ["result:0", "assistant", "Mapped."],
  ]);

  // Only a working subagent of the live query can be stopped.
  assert.equal(await session.stopSubagent("task-1"), false);
  sdk.queries[0].emit(
    { type: "system", subtype: "task_started", task_id: "task-2", description: "Background", prompt: "Watch",
      task_type: "local_agent", uuid: "s4", session_id: "s" });
  await new Promise((resolve) => setTimeout(resolve, 20));
  assert.equal(await session.stopSubagent("task-2"), true);
  assert.deepEqual(sdk.queries[0].stoppedTasks, ["task-2"]);
  await session.close();
  assert.equal(host.states.at(-1).nativeId, "task-2");
  assert.equal(host.states.at(-1).status, "cancelled", "a subagent ends with the Claude Code that ran it");
});

test("a new thread saves its session with the first message; a saved one is resumed, or replaced after the turn that found it lost", async (t) => {
  const sdk = fakeClaudeSdk({ onPrompt: echoWords });
  const { session, host } = await openClaude(t, sdk);
  // Claude Code has no conversation before a message reached it: a thread that reopens until then must not resume one.
  assert.deepEqual(host.saved, []);
  assert.equal(session.prepare(), undefined);
  await turnOf(session, "first");
  assert.equal(host.saved.length, 1);
  assert.match(host.saved[0], /^[0-9a-f-]{36}$/);
  await turnOf(session, "second");
  assert.equal(host.saved.length, 1);
  assert.equal(sdk.queries.length, 1);
  assert.equal(sdk.queries[0].options.sessionId, host.saved[0]);
  await session.close();

  // A Claude Code that never took the message keeps the session new: the next query starts it again.
  let starts = 0;
  const slow = fakeClaudeSdk({
    onPrompt: echoWords,
    init: () => {
      starts += 1;
      if (starts === 1) throw new Error("spawn claude ENOENT");
      return {};
    },
  });
  const { session: unstarted, host: unstartedHost } = await openClaude(t, slow);
  assert.match((await turnOf(unstarted, "hello")).error, /^Claude Code could not start/);
  assert.deepEqual(unstartedHost.saved, []);
  assert.deepEqual(await turnOf(unstarted, "hello"), { text: "hello" });
  assert.equal(slow.queries[1].options.resume, undefined);
  assert.equal(slow.queries[1].options.sessionId, unstartedHost.saved[0]);
  assert.equal(slow.queries[0].options.sessionId, unstartedHost.saved[0]);
  await unstarted.close();

  const resumed = fakeClaudeSdk({ onPrompt: echoWords });
  const { session: again, host: againHost } = await openClaude(t, resumed, { session: "11111111-2222-3333-4444-555555555555" });
  await turnOf(again, "more");
  assert.deepEqual(againHost.saved, []);
  assert.equal(resumed.queries[0].options.resume, "11111111-2222-3333-4444-555555555555");
  assert.equal(resumed.queries[0].options.sessionId, undefined);
  await again.close();

  const missing = (record) => {
    if (!record.options.resume) return {};
    const error = `No conversation found with session ID: ${record.options.resume}`;
    record.emit({ type: "result", subtype: "error_during_execution", is_error: true, errors: [error] });
    record.fail(new Error(`Claude Code returned an error result: ${error}`));
    throw new Error(`Claude Code returned an error result: ${error}`);
  };
  const gone = fakeClaudeSdk({ onPrompt: echoWords, init: missing });
  const { session: lost, host: lostHost } = await openClaude(t, gone, { session: "11111111-2222-3333-4444-555555555555" });
  assert.equal(lost.lostSession, false);
  // As T3 Code does, the turn fails and says so, and the message sent again starts a new conversation, which the
  // worker gives the thread's history.
  assert.deepEqual(await turnOf(lost, "hello"), { text: "", error: notFound });
  assert.equal(lost.lostSession, true);
  assert.equal(gone.queries.length, 1);
  assert.equal(gone.queries[0].closed, true);
  assert.deepEqual(lostHost.saved, []);
  assert.deepEqual(await turnOf(lost, "again"), { text: "again" });
  assert.equal(lost.lostSession, false);
  assert.equal(gone.queries.length, 2);
  assert.equal(gone.queries[1].options.resume, undefined);
  assert.equal(gone.queries[1].options.sessionId, lostHost.saved[0]);
  assert.notEqual(lostHost.saved[0], "11111111-2222-3333-4444-555555555555");
  assert.deepEqual(lostHost.notices, []);
  await lost.close();

  // The worker starts Claude Code before it puts the prompt together: the loss is known for this turn, which goes to
  // a new conversation at once instead of failing first.
  const prepared = fakeClaudeSdk({ onPrompt: echoWords, init: missing });
  const { session: ahead, host: aheadHost } = await openClaude(t, prepared, { session: "11111111-2222-3333-4444-555555555555" });
  await ahead.prepare();
  assert.equal(ahead.lostSession, true);
  assert.deepEqual(aheadHost.saved, []);
  assert.deepEqual(await turnOf(ahead, "hello"), { text: "hello" });
  assert.equal(ahead.lostSession, false);
  assert.equal(prepared.queries.length, 2);
  assert.equal(prepared.queries[0].options.resume, "11111111-2222-3333-4444-555555555555");
  assert.equal(prepared.queries[0].closed, true);
  assert.equal(prepared.queries[1].options.resume, undefined);
  assert.equal(prepared.queries[1].options.sessionId, aheadHost.saved[0]);
  assert.equal(aheadHost.saved.length, 1);
  // The query it started stays for the turn, and a running one is not started again.
  assert.equal(ahead.prepare(), undefined);
  await ahead.close();

  const held = fakeClaudeSdk({ onPrompt: echoWords });
  const { session: kept } = await openClaude(t, held, { session: "11111111-2222-3333-4444-555555555555" });
  await kept.prepare();
  assert.equal(kept.lostSession, false);
  assert.deepEqual(await turnOf(kept, "more"), { text: "more" });
  assert.equal(held.queries.length, 1);
  assert.equal(held.queries[0].options.resume, "11111111-2222-3333-4444-555555555555");
  await kept.close();

  // Any other failure to start waits for the turn, which reports it without starting Claude Code again.
  let attempts = 0;
  const broken = fakeClaudeSdk({
    onPrompt: echoWords,
    init: () => {
      attempts += 1;
      if (attempts === 1) throw new Error("spawn claude ENOENT");
      return {};
    },
  });
  const { session: failed } = await openClaude(t, broken, { session: "11111111-2222-3333-4444-555555555555" });
  await failed.prepare();
  assert.equal(failed.lostSession, false);
  assert.match((await turnOf(failed, "hello")).error, /^Claude Code could not start/);
  assert.equal(broken.queries.length, 1);
  await failed.prepare();
  assert.deepEqual(await turnOf(failed, "hello"), { text: "hello" });
  assert.equal(broken.queries[1].options.resume, "11111111-2222-3333-4444-555555555555");
  await failed.close();

  // A loss Claude Code reports only after it started, once the worker has put the prompt together without the
  // history, fails the turn instead of going on in a conversation that knows nothing of the thread. The report may
  // reach tncode after the turn has its query (0) or before (1).
  for (const ticks of [0, 1]) {
    const afterStart = fakeClaudeSdk({
      onPrompt: (record, message) => (record.options.resume ? undefined : echoWords(record, message)),
    });
    const { session: raced, host: racedHost } = await openClaude(t, afterStart, { session: "11111111-2222-3333-4444-555555555555" });
    await raced.prepare();
    afterStart.queries[0].emit({ type: "result", subtype: "error_during_execution", is_error: true,
      errors: ["No conversation found with session ID: 11111111-2222-3333-4444-555555555555"] });
    for (let tick = 0; tick < ticks; tick += 1) await Promise.resolve();
    // The report is on its way when the turn begins: the worker read the session as held.
    assert.equal(raced.lostSession, false);
    assert.deepEqual(await turnOf(raced, "hello"), { text: "", error: notFound }, `ticks=${ticks}`);
    assert.equal(afterStart.queries.length, 1);
    assert.deepEqual(racedHost.saved, []);
    assert.equal(raced.lostSession, true);
    assert.equal(raced.prepare(), undefined);
    assert.equal(raced.lostSession, true);
    assert.deepEqual(await turnOf(raced, "again"), { text: "again" });
    assert.equal(raced.lostSession, false);
    assert.equal(afterStart.queries[1].options.resume, undefined);
    assert.equal(afterStart.queries[1].options.sessionId, racedHost.saved[0]);
    await raced.close();
  }

  // Claude Code may also report it once the turn has started.
  const late = fakeClaudeSdk({
    onPrompt: (record, message) => {
      if (!record.options.resume) return echoWords(record, message);
      record.emit({ type: "result", subtype: "error_during_execution", is_error: true,
        errors: [`No conversation found with session ID: ${record.options.resume}`] });
    },
  });
  const { session: later, host: laterHost } = await openClaude(t, late, { session: "11111111-2222-3333-4444-555555555555" });
  assert.deepEqual(await turnOf(later, "hello"), { text: "", error: notFound });
  assert.equal(later.lostSession, true);
  assert.deepEqual(await turnOf(later, "again"), { text: "again" });
  assert.equal(late.queries.length, 2);
  assert.equal(late.queries[0].closed, true);
  assert.equal(late.queries[1].options.sessionId, laterHost.saved[0]);
  await later.close();
});

test("a thread that moved to Claude and reopens before its first message there starts a session, not a resume", async (t) => {
  const sessionDir = folder(t);
  writeFileSync(join(sessionDir, agentThreadFile), JSON.stringify({ version: 1, agent: "codex", session: "codex-thread" }) + "\n");
  writeFileSync(join(sessionDir, agentMessagesFile),
    JSON.stringify({ id: "m1", at: 1, role: "user", text: "question", provider: "codex", model: "gpt-test" }) + "\n" +
    JSON.stringify({ id: "m2", at: 2, role: "assistant", text: "answer", provider: "codex", session: "codex-thread" }) + "\n");
  const saved = () => JSON.parse(readFileSync(join(sessionDir, agentThreadFile), "utf8"));
  const openThread = async (sdk) => {
    const transcript = openAgentTranscript(sessionDir, { agent: "claude" });
    const host = fakeHost();
    host.saveSession = (id) => transcript.saveSession(id);
    const { session } = await openClaude(t, sdk, { session: transcript.session, host });
    return { transcript, session };
  };

  // Choosing a Claude model opens the thread on Claude; choosing another, or coming back to the thread, opens it again.
  const unused = fakeClaudeSdk({ onPrompt: echoWords });
  const first = await openThread(unused);
  await first.session.close();
  assert.equal(unused.queries.length, 0);
  assert.equal(saved().session, null);

  const sdk = fakeClaudeSdk({ onPrompt: echoWords });
  const second = await openThread(sdk);
  // The handoff from Codex is still owed, and Claude Code is not asked for a conversation it never had.
  assert.deepEqual(second.transcript.catchUp, { after: undefined, from: "codex" });
  assert.equal(second.session.prepare(), undefined);
  assert.deepEqual(await turnOf(second.session, "continue"), { text: "continue" });
  assert.equal(sdk.queries.length, 1);
  assert.equal(sdk.queries[0].options.resume, undefined);
  assert.equal(saved().session, sdk.queries[0].options.sessionId);
  await second.session.close();

  // From here on Claude Code holds the conversation, and the thread resumes it.
  const later = fakeClaudeSdk({ onPrompt: echoWords });
  const third = await openThread(later);
  assert.deepEqual(await turnOf(third.session, "more"), { text: "more" });
  assert.equal(later.queries[0].options.resume, sdk.queries[0].options.sessionId);
  await third.session.close();
});

test("a fork's session is Claude Code's copy of the source session, cut after the fork's turn", async (t) => {
  // Each turn names Claude's last top-level message, where a fork cuts the session.
  const marked = fakeClaudeSdk({
    onPrompt: (record, message) => {
      const named = (uuid, messages) => messages.map((sent) => (sent.type === "assistant" ? { ...sent, uuid } : sent));
      record.emit(...named("message-1", reply(message.uuid, "Looking")),
        ...named("message-child", reply(message.uuid, "Inside", { parent: "tool_0" })),
        ...named("message-2", reply(message.uuid, "Done")), result(message.uuid));
    },
  });
  const { session: source } = await openClaude(t, marked);
  assert.equal((await turnOf(source, "hello")).cursor, "message-2");
  await source.close();

  const saved = "11111111-2222-3333-4444-555555555555";
  const copy = "99999999-2222-3333-4444-555555555555";
  const requests = [];
  const forkSession = async (request) => {
    requests.push(request);
    return copy;
  };
  const sdk = fakeClaudeSdk({ onPrompt: echoWords });
  const { session, host, home } = await openClaude(t, sdk, { forkSession });
  // A turn the session has gone on from is cut at its message; without one Claude Code is not asked.
  assert.equal(await session.fork({ session: saved, latest: false }), false);
  assert.deepEqual(requests, []);
  assert.equal(await session.fork({ session: saved, cursor: "message-2", latest: false, next: "message-3" }), true);
  assert.deepEqual(requests.map(({ env, ...request }) => request), [{ session: saved, cursor: "message-2", cwd: home }]);
  // The copy is looked for with the thread's own Claude environment.
  assert.equal(requests[0].env.HOME, home);
  assert.equal("CLAUDE_CODE_SESSION_ID" in requests[0].env, false);
  assert.deepEqual(host.saved, [copy]);
  assert.equal(session.lostSession, false);
  // The fork's turns resume the copy.
  assert.deepEqual(await turnOf(session, "next"), { text: "next" });
  assert.equal(sdk.queries.length, 1);
  assert.equal(sdk.queries[0].options.resume, copy);
  assert.equal(sdk.queries[0].options.sessionId, undefined);
  await session.close();

  // A turn that is still the session's last takes the whole session; a query that already runs closes for the copy.
  const running = fakeClaudeSdk({ onPrompt: echoWords });
  const whole = await openClaude(t, running, { forkSession });
  await turnOf(whole.session, "/context");
  assert.equal(await whole.session.fork({ session: saved, latest: true }), true);
  assert.deepEqual(requests.slice(1).map(({ env, ...request }) => request), [{ session: saved, cursor: undefined, cwd: whole.home }]);
  assert.equal(running.queries[0].closed, true);
  await turnOf(whole.session, "next");
  assert.equal(running.queries[1].options.resume, copy);
  await whole.session.close();

  // A session Claude Code cannot copy leaves the fork its new one, which the worker gives the history.
  const failing = fakeClaudeSdk({ onPrompt: echoWords });
  const refused = await openClaude(t, failing, {
    forkSession: async () => { throw new AgentError("fork_failed", "Claude Code could not copy the conversation."); },
  });
  await assert.rejects(refused.session.fork({ session: saved, cursor: "message-2", latest: true }), /could not copy/);
  assert.deepEqual(refused.host.saved, []);
  await turnOf(refused.session, "next");
  assert.equal(refused.host.saved.length, 1);
  assert.equal(failing.queries[0].options.sessionId, refused.host.saved[0]);
  assert.equal(failing.queries[0].options.resume, undefined);
  await refused.session.close();
});

test("Claude Code's SDK copies a session of the thread's folder and config folder, up to a message", async (t) => {
  const root = folder(t);
  const cwd = join(root, "project");
  const config = join(root, "config");
  // Claude Code keeps a folder's sessions under its config folder, named after the folder's path.
  const sessions = join(config, "projects", cwd.replace(/[^a-zA-Z0-9]/g, "-"));
  mkdirSync(cwd);
  mkdirSync(sessions, { recursive: true });
  const session = "11111111-2222-4333-8444-555555555555";
  const ids = [1, 2, 3, 4].map((number) => `aaaaaaaa-0000-4000-8000-00000000000${number}`);
  const line = (index, type, text) => JSON.stringify({
    parentUuid: index ? ids[index - 1] : null, isSidechain: false, userType: "external", cwd, sessionId: session,
    version: "2.0.0", type, uuid: ids[index], timestamp: new Date(1_700_000_000_000 + index * 1000).toISOString(),
    message: type === "user" ? { role: "user", content: text }
      : { id: `msg_${index}`, type: "message", role: "assistant", model: "claude", content: [{ type: "text", text }] },
  });
  writeFileSync(join(sessions, `${session}.jsonl`),
    [line(0, "user", "one"), line(1, "assistant", "first"), line(2, "user", "two"), line(3, "assistant", "second")].join("\n") + "\n");
  const env = { PATH: process.env.PATH, HOME: join(root, "home"), CLAUDE_CONFIG_DIR: config };
  const copied = (id) => readFileSync(join(sessions, `${id}.jsonl`), "utf8").trim().split("\n").map((entry) => JSON.parse(entry))
    .filter(({ type }) => type === "user" || type === "assistant")
    .map(({ sessionId, message }) => [sessionId, typeof message.content === "string" ? message.content : message.content[0].text]);

  const cut = await forkClaudeSession({ session, cursor: ids[1], cwd, env });
  assert.notEqual(cut, session);
  assert.deepEqual(copied(cut), [[cut, "one"], [cut, "first"]]);
  const whole = await forkClaudeSession({ session, cwd, env });
  assert.deepEqual(copied(whole).map(([, text]) => text), ["one", "first", "two", "second"]);
  assert.equal(copied(session).length, 4);

  // A session of another folder or config folder, and a message the session does not hold, are not copied.
  const failed = { code: "fork_failed", message: "Claude Code could not copy the conversation." };
  await assert.rejects(forkClaudeSession({ session, cwd: root, env }), failed);
  await assert.rejects(forkClaudeSession({ session, cwd, env: { ...env, CLAUDE_CONFIG_DIR: join(root, "other") } }), failed);
  await assert.rejects(forkClaudeSession({ session, cursor: "aaaaaaaa-0000-4000-8000-000000000009", cwd, env }), failed);
});

test("a fresh session closes the query and starts the next turn in a new Claude conversation", async (t) => {
  const sdk = fakeClaudeSdk({ onPrompt: echoWords });
  const host = fakeHost();
  const readings = [];
  host.contextUsage = (usage) => readings.push(usage);
  const { session } = await openClaude(t, sdk, { session: "11111111-2222-3333-4444-555555555555", host });
  await turnOf(session, "before");
  assert.equal(sdk.queries[0].options.resume, "11111111-2222-3333-4444-555555555555");
  await session.freshSession();
  assert.equal(sdk.queries[0].closed, true);
  assert.equal(host.saved.length, 1);
  assert.notEqual(host.saved[0], "11111111-2222-3333-4444-555555555555");
  assert.equal(readings.at(-1), undefined);
  assert.deepEqual(await turnOf(session, "after"), { text: "after" });
  assert.equal(sdk.queries.length, 2);
  assert.equal(sdk.queries[1].options.sessionId, host.saved[0]);
  assert.equal(sdk.queries[1].options.resume, undefined);
  await session.close();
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

test("Claude Code lists skills from the selected account, and a $skill the user typed runs as /skill", async (t) => {
  const home = folder(t);
  const skill = join(home, ".claude-work", "skills", "deploy", "SKILL.md");
  mkdirSync(dirname(skill), { recursive: true });
  writeFileSync(skill, "---\ndescription: Ship it\n---\nDeploy.\n");
  const sdk = fakeClaudeSdk({ onPrompt: (record, message) => record.emit(...reply(message.uuid, "Done."), result(message.uuid)) });
  const { session } = await openClaude(t, sdk, { home, runtime: { namedClaude: true, home: ".claude-work" } });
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
  const builtin = await status({ runtime: { ...runtime, home: "relative" }, cwd: home }, { ...seams, query: signedOut.query });
  assert.match(builtin.error, /claude auth login/);
  assert.ok(builtin.error.includes(resolve("relative")));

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

// Stands in for Claude's /usage endpoint: answers each bearer token from `answers` and records what it was asked.
function usageEndpoint(t, answers) {
  const asked = [];
  const fetch = async (url, init) => {
    const headers = new Headers(init.headers);
    asked.push({ url, authorization: headers.get("authorization"), beta: headers.get("anthropic-beta") });
    const answer = answers[headers.get("authorization")?.replace(/^Bearer /, "")];
    return answer ? answer() : Response.json({ error: { type: "authentication_error" } }, { status: 401 });
  };
  return { asked, limitsRequest: { fetch, directory: folder(t) } };
}

const signIn = (access, more = {}) => ({ access, ...more });

test("limits read the subscription windows with Claude Code's saved sign-in, without starting it", async (t) => {
  const home = folder(t);
  const runtime = { namedClaude: true, binaryPath: program.path, home: "~/other",
    env: { HOME: home, ANTHROPIC_BASE_URL: "https://shell-gateway.example", CLAUDE_CODE_OAUTH_TOKEN: "shell-token" },
    launchArgs: `--settings '{"env":{"ACCOUNT":"other"}}' --mcp-config unused.json` };
  const sdk = fakeClaudeSdk();
  const endpoint = usageEndpoint(t, { saved: () => Response.json({
    five_hour: { utilization: 0, resets_at: "2026-11-30T17:00:00Z" },
    seven_day: { utilization: 60, resets_at: null },
    seven_day_sonnet: { utilization: 12.5, resets_at: null },
    limits: [
      { kind: "session", group: "session", percent: 0, resets_at: "2026-11-30T17:00:00Z", scope: null },
      { kind: "weekly_all", group: "weekly", percent: 60, resets_at: null, scope: null },
      { kind: "weekly_scoped", group: "weekly", percent: 41, resets_at: "2026-12-04T09:00:00Z",
        scope: { model: { id: null, display_name: "Fable" }, surface: null } },
      { kind: "weekly_scoped", percent: 99, scope: { model: { display_name: "sonnet" }, surface: null } },
      { kind: "weekly_scoped", percent: 5, scope: { model: { display_name: " " }, surface: null } },
      { kind: "weekly_scoped", percent: null, scope: { model: { display_name: "Haiku" }, surface: null } },
      { kind: "weekly_scoped", percent: 7, scope: { model: { display_name: "Mythos" }, surface: "cowork" } },
    ],
  }) });
  const folders = [];
  const limits = await readLimits({ runtime, cwd: home }, {
    query: sdk.query,
    findAgent(name, options) {
      assert.equal(name, "claude");
      assert.equal(options.binaryPath, program.path);
      assert.equal(options.namedClaude, true);
      return program;
    },
    readCredential: async (env) => {
      folders.push(env.CLAUDE_CONFIG_DIR);
      return signIn("saved", { plan: "team", scopes: ["user:inference", "user:profile"] });
    },
    limitsRequest: endpoint.limitsRequest,
  });
  assert.deepEqual(limits, { plan: "team", windows: [
    { id: "five_hour", kind: "session", usedPercent: 0, resetsAt: "2026-11-30T17:00:00.000Z", windowMinutes: 300 },
    { id: "seven_day", kind: "weekly", usedPercent: 60, windowMinutes: 10080 },
    { id: "seven_day_sonnet", kind: "weekly", usedPercent: 12.5, windowMinutes: 10080, model: "Sonnet" },
    { id: "seven_day_model:Fable", kind: "weekly", usedPercent: 41, resetsAt: "2026-12-04T09:00:00.000Z",
      windowMinutes: 10080, model: "Fable" },
  ] });
  // A named account's own sign-in, not the shell's token or endpoint.
  assert.deepEqual(folders, [join(home, "other")]);
  assert.deepEqual(endpoint.asked, [
    { url: "https://api.anthropic.com/api/oauth/usage", authorization: "Bearer saved", beta: "oauth-2025-04-20" },
  ]);
  assert.equal(sdk.queries.length, 0);
});

// The app reads limits only for accounts whose status supports them, so readLimits does not check again.
test("status reports no subscription limits for signed-out, API key, cloud provider and gateway accounts", async (t) => {
  const home = folder(t);
  const subscriber = { tokenSource: "claude.ai", subscriptionType: "max" };
  for (const [account, args] of [
    [{ tokenSource: "none" }, ""],
    [{ ...subscriber, apiKeySource: "ANTHROPIC_API_KEY" }, ""],
    [{ ...subscriber, tokenSource: "ANTHROPIC_AUTH_TOKEN" }, ""],
    [{ ...subscriber, apiProvider: "bedrock" }, ""],
    [{ ...subscriber, apiProvider: "gateway" }, ""],
    [{}, ""],
    [subscriber, `--settings '{"env":{"ANTHROPIC_BASE_URL":"https://example.org"}}'`],
  ]) {
    const sdk = fakeClaudeSdk({ init: { account } });
    const info = await status({ runtime: { env: { HOME: home }, launchArgs: args } },
      { query: sdk.query, findAgent: () => program, programVersion: () => "2.1.332" });
    assert.ok(!info.supportsLimits);
  }
});

test("Claude Code starts only to renew a missing or rejected sign-in, and once per read", async (t) => {
  const runtime = { env: { HOME: folder(t) } };
  const windows = [{ id: "five_hour", kind: "session", usedPercent: 10, windowMinutes: 300 }];
  const usage = () => Response.json({ five_hour: { utilization: 10 } });
  const subscriber = { account: { tokenSource: "claude.ai", subscriptionType: "max" } };
  const read = async (saved, renewed, answers, init = subscriber) => {
    let credential = saved;
    const sdk = fakeClaudeSdk({ init: () => {
      credential = renewed;
      return init;
    } });
    const endpoint = usageEndpoint(t, answers);
    const limits = await readLimits({ runtime }, { query: sdk.query, findAgent: () => program,
      readCredential: async () => credential, limitsRequest: endpoint.limitsRequest });
    assert.ok(sdk.queries.every((probe) => probe.closed && !probe.prompts.length));
    return { limits, starts: sdk.queries.length, asked: endpoint.asked.map(({ authorization }) => authorization) };
  };

  // An expired sign-in is asked as it is; the endpoint's 401 starts Claude Code.
  assert.deepEqual(await read(signIn("expired"), signIn("new"), { new: usage }),
    { limits: { windows }, starts: 1, asked: ["Bearer expired", "Bearer new"] });
  assert.deepEqual(await read(signIn("saved"), signIn("new"), { saved: usage }),
    { limits: { windows }, starts: 0, asked: ["Bearer saved"] });
  assert.deepEqual(await read(undefined, signIn("new"), { new: usage }),
    { limits: { windows }, starts: 1, asked: ["Bearer new"] });
  assert.deepEqual(await read(signIn("stale"), signIn("stale"), {}),
    { limits: { error: "sign_in_again" }, starts: 1, asked: ["Bearer stale"] });
  assert.deepEqual(await read(signIn("stale"), signIn("new"), {}),
    { limits: { error: "sign_in_again" }, starts: 1, asked: ["Bearer stale", "Bearer new"] });
  assert.deepEqual(await read(undefined, signIn("new"), {}),
    { limits: { error: "sign_in_again" }, starts: 1, asked: ["Bearer new"] });
  assert.deepEqual(await read(undefined, undefined, {}), { limits: { error: "unavailable" }, starts: 1, asked: [] });
  assert.deepEqual(await read(signIn("stale"), undefined, {}, { account: { tokenSource: "none" } }),
    { limits: { error: "signed_out" }, starts: 1, asked: ["Bearer stale"] });
});

test("a 429 from the usage endpoint holds the account's reads back without starting Claude Code", async (t) => {
  const runtime = { env: { HOME: folder(t) } };
  const sdk = fakeClaudeSdk({ init: { account: { tokenSource: "claude.ai" } } });
  let clock = Date.parse("2026-12-11T08:50:00Z");
  let limited = true;
  const endpoint = usageEndpoint(t, { saved: () => limited
    ? Response.json({ error: { type: "rate_limit_error", message: "Rate limited. Please try again later." } },
      { status: 429, headers: { "retry-after": "3479" } })
    : Response.json({ five_hour: { utilization: 3 } }) });
  const seams = { query: sdk.query, findAgent: () => program, readCredential: async () => signIn("saved"),
    limitsRequest: { ...endpoint.limitsRequest, now: () => clock } };

  assert.deepEqual(await readLimits({ runtime }, seams), { error: "rate_limited", retryAfter: 3479 });
  clock += 79_000;
  limited = false;
  assert.deepEqual(await readLimits({ runtime }, seams), { error: "rate_limited", retryAfter: 3400 });
  assert.equal(endpoint.asked.length, 1);
  clock += 3_400_000;
  assert.deepEqual(await readLimits({ runtime }, seams),
    { windows: [{ id: "five_hour", kind: "session", usedPercent: 3, windowMinutes: 300 }] });
  assert.equal(endpoint.asked.length, 2);
  assert.equal(sdk.queries.length, 0);
});

test("limits follow the token Claude Code would use, and skip sign-ins that cannot read them", async (t) => {
  const home = folder(t);
  const sdk = fakeClaudeSdk({ init: { account: { tokenSource: "claude.ai" } } });
  const read = async (runtime, saved, answers = {}) => {
    const endpoint = usageEndpoint(t, answers);
    const limits = await readLimits({ runtime, cwd: home }, { query: sdk.query, findAgent: () => program,
      readCredential: async () => saved, limitsRequest: endpoint.limitsRequest });
    return { limits, asked: endpoint.asked.map(({ authorization }) => authorization) };
  };
  const usage = () => Response.json({ five_hour: { utilization: 1 } });
  const windows = [{ id: "five_hour", kind: "session", usedPercent: 1, windowMinutes: 300 }];

  assert.deepEqual(await read({ env: { HOME: home, CLAUDE_CODE_OAUTH_TOKEN: "shell" } }, signIn("saved"), { shell: usage }),
    { limits: { windows }, asked: ["Bearer shell"] });
  assert.deepEqual(await read({ env: { HOME: home }, launchArgs: `--settings '{"env":{"CLAUDE_CODE_OAUTH_TOKEN":"flag"}}'` },
    signIn("saved"), { flag: usage }), { limits: { windows }, asked: ["Bearer flag"] });
  // Claude Code cannot renew a token it was handed.
  assert.deepEqual(await read({ env: { HOME: home, CLAUDE_CODE_OAUTH_TOKEN: "shell" } }, signIn("saved")),
    { limits: { error: "sign_in_again" }, asked: ["Bearer shell"] });
  assert.deepEqual(await read({ env: { HOME: home, CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR: "3" } }, signIn("saved")),
    { limits: { error: "unavailable" }, asked: [] });
  assert.deepEqual(await read({ env: { HOME: home } }, signIn("saved", { scopes: ["user:inference"] })),
    { limits: { error: "unavailable" }, asked: [] });
  assert.deepEqual(await read({ env: { HOME: home } }, signIn("saved"), { saved: () => Response.json({}) }),
    { limits: { error: "unavailable" }, asked: ["Bearer saved"] });
  assert.equal(sdk.queries.length, 0);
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

test("the context window follows the root model call's usage, the catalog's window and compaction, as in T3 Code", async (t) => {
  const usage = (input, cached, output) => ({ input_tokens: input, cache_creation_input_tokens: 2_000,
    cache_read_input_tokens: cached, output_tokens: output });
  const sdk = fakeClaudeSdk({
    onPrompt: (record, message) => {
      const echo = { parent_tool_use_id: null, user_message_uuid: message.uuid };
      const id = `msg_${record.prompts.length}`;
      if (record.prompts.length === 1) {
        record.emit(
          { type: "stream_event", event: { type: "message_start", message: { id, usage: usage(10, 80_000, 1) } }, ...echo },
          { type: "stream_event", event: { type: "message_delta", usage: { output_tokens: 300 } }, ...echo },
          { type: "assistant", message: { id, model: "claude-opus-5-5", content: [{ type: "text", text: "a" }],
            usage: usage(10, 80_000, 1) }, ...echo },
          // A subagent's calls fill its own context, not the thread's.
          { type: "assistant", parent_tool_use_id: "task-1", user_message_uuid: message.uuid,
            message: { id: "sub", model: "claude-haiku-4-5", content: [], usage: usage(900_000, 0, 1) } },
          // The catalog's window wins over the one a result reports, as T3 Code's claudeContextWindow reads it.
          result(message.uuid, { modelUsage: {
            "claude-opus-5-5": { contextWindow: 200_000 }, "claude-haiku-4-5": { contextWindow: 100_000 },
          } }),
        );
      } else if (record.prompts.length === 2) {
        record.emit(
          { type: "system", subtype: "compact_boundary", compact_metadata: { trigger: "auto", pre_tokens: 190_000,
            post_tokens: 30_000 }, ...echo },
          // An answer from before the prompt's input arrives carries no input yet.
          { type: "stream_event", event: { type: "message_start", message: { id, usage: { output_tokens: 1 } } }, ...echo },
          { type: "assistant", message: { id, model: "claude-opus-5-5", content: [{ type: "text", text: "b" }],
            usage: { input_tokens: 5, cache_read_input_tokens: 31_000, output_tokens: 40 } }, ...echo },
          result(message.uuid, { modelUsage: { "claude-opus-5-5": { contextWindow: 200_000 } } }),
        );
      } else {
        // A compaction Claude did not count leaves the context unknown until the next reading.
        record.emit(
          { type: "system", subtype: "compact_boundary", compact_metadata: { trigger: "manual", pre_tokens: 40_000 },
            ...echo },
          result(message.uuid),
        );
      }
    },
  });
  const host = fakeHost();
  host.usages = [];
  host.contextUsage = (value) => host.usages.push(value);
  host.contextCompaction = (afterTokens) => host.usages.push({ compacted: afterTokens });
  host.windows = [];
  host.contextWindow = (model, tokens) => host.windows.push([model, tokens]);
  const { session } = await openClaude(t, sdk, {
    host, runtime: { env: { HOME: folder(t), PATH: "/usr/bin:/bin", CLAUDE_CODE_AUTO_COMPACT_WINDOW: "150000" } },
  });
  await turnOf(session, "first");
  // The window is known from the first reading, so the bar and the tick show while the first turn runs. A result that
  // reports a new window reads the usage again, as T3 Code does.
  assert.deepEqual(host.usages, [
    { usedTokens: 82_011, maxTokens: 1_000_000, autoCompactThreshold: 117_000 },
    { usedTokens: 82_310, maxTokens: 1_000_000, autoCompactThreshold: 117_000 },
    { usedTokens: 82_310, maxTokens: 1_000_000, autoCompactThreshold: 117_000 },
  ]);
  assert.deepEqual(host.windows, [["claude-opus-5-5", 200_000], ["claude-haiku-4-5", 100_000]]);
  host.usages.length = 0;
  await turnOf(session, "second");
  assert.deepEqual(host.usages, [
    { compacted: 30_000 },
    { usedTokens: 30_000, maxTokens: 1_000_000, autoCompactThreshold: 117_000 },
    { usedTokens: 31_045, maxTokens: 1_000_000, autoCompactThreshold: 117_000 },
  ]);
  host.usages.length = 0;
  await turnOf(session, "third");
  assert.deepEqual(host.usages, [{ compacted: undefined }]);
  await session.close();
});

test("Claude's window comes from the catalog's 200k/1M choice, else from the window reported for the model it sends", async (t) => {
  const usage = { input_tokens: 40_000, output_tokens: 10 };
  const sdk = fakeClaudeSdk({
    onPrompt: (record, message) => {
      const echo = { parent_tool_use_id: null, user_message_uuid: message.uuid };
      const model = record.options.model;
      record.emit(
        { type: "assistant", message: { id: `msg_${record.prompts.length}`, model, content: [{ type: "text", text: "a" }],
          usage }, ...echo },
        result(message.uuid, { modelUsage: { [model]: { contextWindow: 256_000 } } }),
      );
    },
  });
  const firstReading = async (options) => {
    const host = fakeHost();
    host.usages = [];
    host.contextUsage = (value) => host.usages.push(value);
    host.contextWindow = () => {};
    const { session } = await openClaude(t, sdk, { host, ...options });
    await turnOf(session, "count");
    await turnOf(session, "again");
    await session.close();
    return host.usages;
  };
  const used = 40_010;
  assert.deepEqual((await firstReading({ model: "claude-opus-4-6" }))[0],
    { usedTokens: used, maxTokens: 1_000_000, autoCompactThreshold: undefined }, "Opus 4.6 runs at 1M by default.");
  assert.deepEqual((await firstReading({ model: "claude-opus-4-6", modelOptions: { contextWindow: "200k" } }))[0],
    { usedTokens: used, maxTokens: 200_000, autoCompactThreshold: undefined });
  assert.deepEqual((await firstReading({ model: "claude-sonnet-4-6" }))[0],
    { usedTokens: used, maxTokens: 200_000, autoCompactThreshold: undefined }, "Sonnet 4.6 runs at 200k by default.");
  assert.deepEqual((await firstReading({ model: "claude-sonnet-4-6", modelOptions: { contextWindow: "1m" } }))[0],
    { usedTokens: used, maxTokens: 1_000_000, autoCompactThreshold: undefined });
  assert.deepEqual((await firstReading({ model: "claude-haiku-4-5" }))[0],
    { usedTokens: used, maxTokens: 200_000, autoCompactThreshold: undefined });
  // A model outside the catalog has no window until a result reports one for the id it sends, then keeps it.
  assert.deepEqual(await firstReading({ model: "claude-next-1" }), [
    { usedTokens: used, maxTokens: undefined, autoCompactThreshold: undefined },
    { usedTokens: used, maxTokens: 256_000, autoCompactThreshold: undefined },
    { usedTokens: used, maxTokens: 256_000, autoCompactThreshold: undefined },
  ]);
  // One an earlier thread reported (the app's contextWindows) counts from the first reading.
  assert.deepEqual((await firstReading({ model: "claude-next-1", contextWindows: { "claude-next-1": 256_000 } }))[0],
    { usedTokens: used, maxTokens: 256_000, autoCompactThreshold: undefined });
  assert.deepEqual((await firstReading({ model: "claude-next-1", contextWindows: { "claude-other": 256_000 } }))[0],
    { usedTokens: used, maxTokens: undefined, autoCompactThreshold: undefined });
});

test("the auto-compact tick shows only for a configured window below the model's, as T3 Code's claudeAutoCompactThreshold", async (t) => {
  assert.equal(claudeAutoCompactThreshold(150_000, 200_000), 117_000);
  assert.equal(claudeAutoCompactThreshold(150_000, undefined), 117_000, "An unknown window keeps the threshold.");
  assert.equal(claudeAutoCompactThreshold(200_000, 200_000), undefined, "Not below the model's window.");
  assert.equal(claudeAutoCompactThreshold(300_000, 200_000), undefined);
  assert.equal(claudeAutoCompactThreshold(undefined, 200_000), undefined, "Claude Code decides alone.");

  const sdk = fakeClaudeSdk({
    onPrompt: (record, message) => {
      record.emit(
        { type: "assistant", message: { id: "m", model: record.options.model, content: [{ type: "text", text: "a" }],
          usage: { input_tokens: 5_000, output_tokens: 1 } }, parent_tool_use_id: null, user_message_uuid: message.uuid },
        result(message.uuid),
      );
    },
  });
  const reading = async (options) => {
    const host = fakeHost();
    host.usages = [];
    host.contextUsage = (value) => host.usages.push(value);
    const { session } = await openClaude(t, sdk, { host, ...options });
    await turnOf(session, "count");
    await session.close();
    return { usage: host.usages[0], settings: sdk.queries.at(-1).options.settings };
  };
  // The instance's Auto-compact after goes to Claude Code and sets the tick.
  assert.deepEqual(await reading({ model: "claude-sonnet-4-6", runtime: { autoCompactWindow: "150000" } }), {
    usage: { usedTokens: 5_001, maxTokens: 200_000, autoCompactThreshold: 117_000 },
    settings: { autoCompactWindow: 150_000, env: { CLAUDE_CODE_AUTO_COMPACT_WINDOW: "150000" } },
  });
  // At or above the model's window there is no tick, though Claude Code still gets the setting.
  assert.deepEqual((await reading({ model: "claude-sonnet-4-6", runtime: { autoCompactWindow: "200000" } })).usage,
    { usedTokens: 5_001, maxTokens: 200_000, autoCompactThreshold: undefined });
  assert.deepEqual((await reading({ model: "claude-opus-5-5", runtime: { autoCompactWindow: "400000" } })).usage,
    { usedTokens: 5_001, maxTokens: 1_000_000, autoCompactThreshold: 367_000 });
  // Without a configured window there is no tick; one outside 100,000 to 1,000,000 is not sent.
  assert.deepEqual(await reading({ model: "claude-opus-5-5" }),
    { usage: { usedTokens: 5_001, maxTokens: 1_000_000, autoCompactThreshold: undefined }, settings: { fastMode: false } });
  assert.deepEqual(await reading({ model: "claude-sonnet-4-6", runtime: { autoCompactWindow: "99999" } }),
    { usage: { usedTokens: 5_001, maxTokens: 200_000, autoCompactThreshold: undefined }, settings: undefined });
});

test("Claude's context counts its last model iteration and its auto-compact window from settings, as in T3 Code", (t) => {
  assert.deepEqual(claudeContextTokens({ input_tokens: 1, cache_read_input_tokens: 2, output_tokens: 3,
    iterations: [{ type: "message", input_tokens: 100, cache_creation_input_tokens: 20, output_tokens: 7 },
      { type: "message", input_tokens: 10, cache_read_input_tokens: 5_000, output_tokens: 70 }, { type: "tool" }] }),
  { input: 5_010, used: 5_080 });
  assert.deepEqual(claudeContextTokens({}), { input: 0, used: 0 });

  const cwd = folder(t);
  const home = folder(t);
  const write = (path, value) => {
    mkdirSync(dirname(path), { recursive: true });
    writeFileSync(path, JSON.stringify(value));
  };
  const window = (options = {}) => claudeAutoCompactWindow({ cwd, home, userHome: home, model: "claude-opus-4-6[1m]",
    ...options });
  assert.equal(window(), undefined, "Claude Code decides alone.");
  write(join(home, "settings.json"), { autoCompactWindow: 400_000 });
  assert.equal(window(), 400_000);
  write(join(cwd, ".claude", "settings.json"), { modelSettings: { "claude-opus-4-6": { autoCompactWindow: 300_000 } } });
  assert.equal(window(), 300_000, "The project's model setting comes first, matched without [1m].");
  assert.equal(window({ launchSettings: { autoCompactWindow: 250_000 } }), 250_000);
  assert.equal(window({ launchSettings: { modelSettings: { "claude-opus-4-6": { autoCompactWindow: "auto" } } } }),
    undefined, "Auto leaves the choice to Claude.");
  assert.equal(window({ env: { CLAUDE_CODE_AUTO_COMPACT_WINDOW: "180000" } }), 180_000);
  assert.equal(window({ env: { CLAUDE_CODE_AUTO_COMPACT_WINDOW: "50000" } }), 300_000, "Too small a window is ignored.");
  assert.equal(window({ setting: "500000", env: { CLAUDE_CODE_AUTO_COMPACT_WINDOW: "180000" } }), 500_000,
    "The instance's Auto-compact after comes before the environment and the settings files.");
  assert.equal(window({ setting: "5000" }), 300_000, "An invalid one is ignored.");
  write(join(cwd, ".claude", "settings.local.json"), { env: { CLAUDE_CODE_AUTO_COMPACT_WINDOW: "200000" } });
  assert.equal(window({ env: { CLAUDE_CODE_AUTO_COMPACT_WINDOW: "180000" } }), 200_000, "Settings env comes first.");
  assert.equal(window({ env: { DISABLE_AUTO_COMPACT: "1" } }), undefined);
  assert.equal(window({ env: { DISABLE_COMPACT: "true" }, setting: "500000" }), undefined,
    "Compaction turned off wins over the instance's setting.");
  assert.equal(window({ launchSettings: { autoCompactEnabled: false } }), undefined);
  write(join(home, "settings.json"), { autoCompactWindow: 400_000, autoCompactEnabled: false });
  assert.equal(window(), undefined, "Auto-compaction is off.");
  assert.equal(window({ setting: "500000" }), undefined);
  assert.equal(window({ launchSettings: { autoCompactEnabled: true } }), 200_000, "The launch argument wins.");
});

test("a worktree reads its main checkout's settings.local.json first, as T3 Code's claudeLocalSettingsDirectory", (t) => {
  const base = folder(t);
  const main = join(base, "repo");
  const worktree = join(base, "worktrees", "feature");
  const write = (path, value) => {
    mkdirSync(dirname(path), { recursive: true });
    writeFileSync(path, typeof value === "string" ? value : JSON.stringify(value));
  };
  write(join(main, ".git", "worktrees", "feature", "commondir"), "../..\n");
  write(join(worktree, ".git"), `gitdir: ${join(main, ".git", "worktrees", "feature")}\n`);
  mkdirSync(join(worktree, "src"), { recursive: true });
  assert.equal(claudeLocalSettingsDirectory(join(worktree, "src"), base), main);
  assert.equal(claudeLocalSettingsDirectory(main, base), main);
  assert.equal(claudeLocalSettingsDirectory(main, main), main, "The home folder's own repository is not used.");
  assert.equal(claudeLocalSettingsDirectory(join(main, "sub"), main), join(main, "sub"));
  assert.equal(claudeLocalSettingsDirectory(join(base, "plain"), "/nowhere"), join(base, "plain"));

  const home = folder(t);
  const window = () => claudeAutoCompactWindow({ cwd: join(worktree, "src"), home, userHome: base, model: "claude-opus-4-6" });
  write(join(worktree, "src", ".claude", "settings.local.json"), { autoCompactWindow: 300_000 });
  assert.equal(window(), 300_000);
  write(join(main, ".claude", "settings.local.json"), { autoCompactWindow: 250_000 });
  assert.equal(window(), 250_000, "The main checkout's local settings come first.");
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

test("a reading says how long Claude keeps the prompt cached and when the cache of the call ends", async (t) => {
  assert.equal(claudePromptCacheTtlMs({ ephemeral_1h_input_tokens: 10, ephemeral_5m_input_tokens: 5 }), 3_600_000);
  assert.equal(claudePromptCacheTtlMs({ ephemeral_1h_input_tokens: 0, ephemeral_5m_input_tokens: 5 }), 300_000);
  assert.equal(claudePromptCacheTtlMs({ ephemeral_1h_input_tokens: 0, ephemeral_5m_input_tokens: 0 }), undefined);
  assert.equal(claudePromptCacheTtlMs(undefined), undefined);
  const usage = (cache) => ({ input_tokens: 10, cache_read_input_tokens: 240_000, cache_creation_input_tokens: 9_000,
    output_tokens: 5, ...(cache && { cache_creation: cache }) });
  let time = 1_700_000_000_000;
  const sdk = fakeClaudeSdk({
    onPrompt: (record, message) => {
      const echo = { parent_tool_use_id: null, user_message_uuid: message.uuid };
      const id = `cache_${record.prompts.length}`;
      if (record.prompts.length === 1) {
        record.emit(
          { type: "stream_event", event: { type: "message_start", message: { id, usage: usage({ ephemeral_1h_input_tokens: 9_000 }) } }, ...echo },
          { type: "stream_event", event: { type: "message_delta", usage: { output_tokens: 300 } }, ...echo },
          result(message.uuid),
        );
      } else {
        // A call tncode did not see start has no known start, so its cache's end is unknown; one that wrote nothing
        // to the cache has no known lifetime.
        record.emit(
          { type: "assistant", message: { id, model: "claude-opus-5-5", content: [], usage: usage({ ephemeral_5m_input_tokens: 9_000 }) }, ...echo },
          { type: "stream_event", event: { type: "message_start", message: { id: `${id}b`, usage: usage({ ephemeral_1h_input_tokens: 0 }) } }, ...echo },
          result(message.uuid),
        );
      }
    },
  });
  const host = fakeHost();
  host.usages = [];
  host.contextUsage = (value) => host.usages.push(value);
  const { session } = await openClaude(t, sdk, { host, clock: () => time });
  await turnOf(session, "first");
  const start = 1_700_000_000_000;
  assert.deepEqual(host.usages.map(({ usedTokens, promptCacheTtlMs, promptCacheExpiresAt }) =>
    [usedTokens, promptCacheTtlMs, promptCacheExpiresAt]), [
    [249_015, 3_600_000, start + 3_600_000], [249_310, 3_600_000, start + 3_600_000],
  ]);
  host.usages.length = 0;
  time += 60_000;
  await turnOf(session, "second");
  assert.deepEqual(host.usages.map(({ promptCacheTtlMs, promptCacheExpiresAt }) => [promptCacheTtlMs, promptCacheExpiresAt]),
    [[300_000, undefined], [undefined, undefined]]);
  await session.close();
});

test("a /compact turn is the compaction: no reply from its command, and the compaction keeps its counts", async (t) => {
  assert.equal(isCompactionCommand(" /Compact "), true);
  assert.equal(isCompactionCommand("/compact focus on tests"), false);
  const sdk = fakeClaudeSdk({
    onPrompt: (record, message) => {
      const echo = { parent_tool_use_id: null, user_message_uuid: message.uuid };
      record.emit(
        { type: "system", subtype: "compact_boundary", compact_metadata: { trigger: "manual", pre_tokens: 250_000,
          post_tokens: 31_000 }, ...echo },
        { type: "assistant", local_command_source: "compact", message: { id: "local", model: "<synthetic>",
          content: [{ type: "text", text: "Compacted. ctrl+o to see full summary" }] }, ...echo },
        result(message.uuid, { result: "Compacted. ctrl+o to see full summary" }),
      );
    },
  });
  const host = fakeHost();
  host.compactions = [];
  host.contextCompaction = (afterTokens, details) => host.compactions.push([afterTokens, details]);
  host.contextUsage = () => {};
  const { session } = await openClaude(t, sdk, { host });
  assert.equal(session.compacts("/compact"), true);
  assert.deepEqual(await turnOf(session, "/compact"), { text: "" });
  assert.deepEqual(host.compactions, [[31_000, { beforeTokens: 250_000 }]]);
  // With an image the message is a prompt, and Claude's words are its reply.
  assert.deepEqual(await turnOf(session, "/compact", { images: [{ mimeType: "image/png", data: png }] }),
    { text: "Compacted. ctrl+o to see full summary" });
  await session.close();
});

test("Claude Code's resume prompt asks in tncode's card unless Compact idle threads is Never", async (t) => {
  const answers = [];
  let dialog;
  const sdk = fakeClaudeSdk({
    onPrompt: async (record, message) => {
      const echo = { parent_tool_use_id: null, user_message_uuid: message.uuid };
      const answer = await record.options.onUserDialog({
        dialogKind: "resume_return", payload: { sessionAgeMinutes: 75.6, estimatedTokens: 250_431, hasPrecomputedSummary: true },
      }, { signal: new AbortController().signal });
      answers.push(answer);
      if (answer.result === "compact") {
        record.emit({ type: "system", subtype: "compact_boundary",
          compact_metadata: { trigger: "manual", pre_tokens: 250_431, post_tokens: 28_000 }, ...echo });
      }
      record.emit(...reply(message.uuid, "resumed"), result(message.uuid));
    },
  });
  const choose = (label) => async (questions) => {
    dialog = questions;
    return label ? { status: "answered", answers: [{ questionID: "1", selected: [label] }] } : { status: "declined" };
  };
  const host = fakeHost({ ask: choose(resumeCompaction.compact) });
  host.compactions = [];
  host.contextCompaction = (afterTokens, details) => host.compactions.push([afterTokens, details]);
  host.contextUsage = () => {};
  host.dismissed = 0;
  host.resumeCompactionDismissed = () => { host.dismissed += 1; };
  const { session } = await openClaude(t, sdk, { host });
  assert.deepEqual(await turnOf(session, "hello"), { text: "resumed" });
  const [{ options }] = sdk.queries;
  assert.deepEqual(options.supportedDialogKinds, ["resume_return"]);
  assert.deepEqual(await options.onUserDialog({ dialogKind: "refusal_fallback_prompt", payload: {} }), { behavior: "cancelled" });
  assert.deepEqual(dialog, [{
    header: "Resume session",
    prompt: "This session is 1h 15m old and uses 250,431 tokens. Compact it before continuing?",
    options: [
      { label: "Compact and continue", description: "Resume with a summary and use fewer tokens." },
      { label: "Keep full history", description: "Resume without changing the conversation." },
      { label: "Don't ask again", description: "Keep full history and skip future resume prompts." },
    ],
    multiSelect: false,
  }]);
  assert.deepEqual(answers.at(-1), { behavior: "completed", result: "compact" });
  assert.deepEqual(host.compactions, [[28_000, { beforeTokens: 250_431, idleAge: "1h 15m" }]]);

  host.ask = choose(resumeCompaction.never);
  await turnOf(session, "again");
  assert.deepEqual(answers.at(-1), { behavior: "completed", result: "never" });
  assert.equal(host.dismissed, 1);
  host.ask = choose(resumeCompaction.keep);
  await turnOf(session, "keep");
  assert.deepEqual(answers.at(-1), { behavior: "completed", result: "continue" });
  host.ask = choose(undefined);
  await turnOf(session, "declined");
  assert.deepEqual(answers.at(-1), { behavior: "cancelled" });
  // The turn that compacts anyway resumes without the question.
  const asked = host.questions.length;
  await turnOf(session, "/compact");
  assert.deepEqual(answers.at(-1), { behavior: "completed", result: "continue" });
  assert.equal(host.questions.length, asked);
  // Only the compaction that answered the prompt reads as idle.
  assert.equal(host.compactions.length, 1);
  await session.close();

  const never = fakeHost({ ask: choose(resumeCompaction.compact) });
  never.contextUsage = () => {};
  const off = await openClaude(t, sdk, { host: never, runtime: { idleCompaction: "off", env: { HOME: folder(t), PATH: "/usr/bin:/bin" } } });
  await turnOf(off.session, "hello");
  assert.deepEqual(answers.at(-1), { behavior: "completed", result: "continue" });
  assert.equal(never.questions.length, 0);
  await off.session.close();
});

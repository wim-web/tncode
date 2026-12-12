import assert from "node:assert/strict";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { chatInstructions } from "./chat-instructions.mjs";
import { assertPublishedStatus } from "./fixtures/agent-status.mjs";
import {
  codexBackgroundTerminals, codexContextUsage, codexSkillMentionText, codexSkills, elicitationAcceptance, open, readLimits,
  status, turnPermissions,
} from "./codex-agent.mjs";

const png = Buffer.from("89504e470d0a1a0a0000000d49484452", "hex").toString("base64");

// The fake app-server runs through a `codex` wrapper outside the repository, as findAgent requires.
function fixture(t, env = {}) {
  const root = mkdtempSync(join(tmpdir(), "codex-agent-test-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const bin = join(root, "bin");
  const cwd = join(root, "project");
  const home = join(root, "home");
  for (const folder of [bin, cwd, home]) mkdirSync(folder);
  const binaryPath = join(bin, "codex");
  const script = join(import.meta.dirname, "fixtures/codex-app-server.mjs");
  writeFileSync(binaryPath, `#!/bin/sh\nexec ${JSON.stringify(process.execPath)} ${JSON.stringify(script)} "$@"\n`);
  chmodSync(binaryPath, 0o700);
  const logPath = join(root, "requests.log");
  writeFileSync(logPath, "");
  const runtime = {
    binaryPath, launchArgs: "", env: { HOME: home, PATH: "/usr/bin:/bin", CODEX_FIXTURE_LOG: logPath, ...env },
  };
  const log = () => readFileSync(logPath, "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line));
  return {
    root, cwd, home, binaryPath, runtime,
    log,
    requests: (method) => log().filter((entry) => entry.method === method),
    responses: () => log().filter((entry) => entry.id !== undefined && entry.method === undefined),
  };
}

function host({ approve = () => true, ask } = {}) {
  const calls = { sessions: [], approvals: [], questions: [] };
  return {
    calls,
    saveSession: (id) => calls.sessions.push(id),
    approve: async (request) => {
      calls.approvals.push(request);
      return approve(request);
    },
    ask: async (questions, signal) => {
      calls.questions.push({ questions, signal });
      return ask ? ask(questions) : { status: "declined" };
    },
    notice() {},
  };
}

const mcp = [
  { name: "tncode_threads", type: "http", url: "http://127.0.0.1:4321/mcp", headers: { Authorization: "Bearer secret" } },
  { name: "tncode_visualize", type: "http", url: "http://127.0.0.1:4322/mcp", headers: { Authorization: "Bearer other" } },
];
const mcpConfig = {
  "mcp_servers.tncode_threads": { url: mcp[0].url, http_headers: { Authorization: "Bearer secret" }, tool_timeout_sec: 3900 },
  "mcp_servers.tncode_visualize": { url: mcp[1].url, http_headers: { Authorization: "Bearer other" }, tool_timeout_sec: 3900 },
  web_search: "live",
};

function assertThreadParams(params, expected) {
  const { developerInstructions, ...rest } = params;
  assert.deepEqual(rest, expected);
  assert.ok(developerInstructions.startsWith(chatInstructions + "\n\n"));
  assert.match(developerInstructions, /wait_agent/);
}

test("Codex streams progress, then keeps it separate from the final answer", async (t) => {
  const { agent } = await session(t, fixture(t));
  const updates = [];
  const result = await agent.turn({ text: "phases", onText: (value) => updates.push(value) });
  const progress = 'Checking the history.\n\n::browser-complete{title="Verified import"}';
  assert.deepEqual(updates, ["Checking the history.", progress, "Import restored."]);
  // Each turn names Codex's id for it, where a fork cuts the thread.
  assert.deepEqual(result, { text: "Import restored.", progress, cursor: "turn-1" });
  const partials = [];
  assert.deepEqual(await agent.turn({ text: "partial-answer", onText: (text) => partials.push(text) }), {
    text: "First result.\n\nSecond result.", progress: "Checking.\n\nChecking again.", cursor: "turn-2",
  });
  assert.ok(partials.includes("Checking.\n\nFirst result.\n\nChecking again."));
  assert.deepEqual(await agent.turn({ text: "no-final-phase" }), { text: "First result.", progress: "Checking.", cursor: "turn-3" });
  assert.deepEqual(await agent.turn({ text: "commentary-only" }), { text: "I need the file to continue.", cursor: "turn-4" });
});

test("a spawned agent's thread becomes its child thread and stays out of the parent's reply", async (t) => {
  const states = [];
  const messages = [];
  const activity = [];
  const fake = { ...host(), subagent: (state) => states.push(state), subagentMessage: (message) => messages.push(message),
    subagentActivity: (entry) => activity.push(entry) };
  const { agent } = await session(t, fixture(t), { host: fake });
  assert.deepEqual(await agent.turn({ text: "subagents" }), { text: "The child says the tests pass.", cursor: "turn-1" });
  assert.deepEqual(states.map(({ nativeId, status, prompt, model, effort, progress, result }) =>
    [nativeId, status, prompt, model, effort, progress, result]), [
    ["thread-child", "running", "Audit the tests", "gpt-test", "low", undefined, undefined],
    ["thread-child", "pending", "Audit the tests", "gpt-test", "low", undefined, undefined],
    ["thread-child", "pending", "Audit the tests", "gpt-test", "low", "npm test", undefined],
    ["thread-child", "pending", "Audit the tests", "gpt-test", "low", "npm test", "Tests pass."],
    ["thread-child", "completed", "Audit the tests", "gpt-test", "low", "npm test", "Tests pass."],
  ]);
  assert.deepEqual(messages.map(({ id, role, text }) => [id, role, text]), [
    ["prompt:0", "user", "Audit the tests"], ["message:child-m1", "assistant", "Tests pass."],
  ]);
  assert.deepEqual(activity, [{ nativeId: "thread-child", text: "npm test" }]);
});

for (const protocol of ["v1", "v2"]) {
  test(`the parent continues with its late subagent's report on ${protocol}`, async (t) => {
    const f = fixture(t);
    const { agent } = await session(t, f, { interactionMode: "plan", effort: "high" });
    assert.deepEqual(await agent.turn({ text: `late-subagent-${protocol}` }),
      { text: "The tests passed.", progress: "WAITING", cursor: "turn-2" });
    const turns = f.requests("turn/start").map(({ params }) => params);
    assert.equal(turns.length, 2);
    const { toolOutput, ...continuation } = turns[1];
    assert.deepEqual(continuation, { ...turns[0], input: [] });
    const names = protocol === "v2" ? ["audit", "review"] : ["audit"];
    assert.deepEqual({ ...toolOutput, output: JSON.parse(toolOutput.output) },
      { name: "subagent_results", namespace: null, retain: true, output:
      names.map((name) => ({ nativeId: `thread-${name}`, ...(protocol === "v2" && { title: `/root/${name}` }),
        status: "completed", result: "Tests pass." })) });
  });
}

test("Codex picks up a report that arrived during the final answer, but never repeats a completed wait", async (t) => {
  const f = fixture(t);
  const { agent } = await session(t, f);
  assert.deepEqual(await agent.turn({ text: "during-answer" }),
    { text: "The tests passed.", progress: "WAITING", cursor: "turn-2" });
  assert.deepEqual(await agent.turn({ text: "during-wait" }), { text: "I read the report.", cursor: "turn-3" });
  assert.equal(f.requests("turn/start").length, 3);
});

for (const action of ["stop", "close"]) {
  test(`${action} while waiting for a late subagent ends the parent turn`, { timeout: 5000 }, async (t) => {
    const f = fixture(t);
    const working = Promise.withResolvers();
    const { agent } = await session(t, f, { host: { ...host(), subagentActivity: working.resolve } });
    assert.equal((await agent.turn({ text: "failed-parent" })).error, "Parent failed.");
    const controller = new AbortController();
    const result = agent.turn({ text: "held-subagent", signal: controller.signal });
    await working.promise;
    assert.equal(await agent.steer({ text: "queued input" }), false);
    if (action === "stop") controller.abort();
    else await agent.close();
    assert.deepEqual(await result, { text: "WAITING", cursor: "turn-2" });
    assert.equal(f.requests("turn/start").length, 2);
    if (action === "stop") {
      assert.deepEqual(f.requests("turn/interrupt").map(({ params }) => params), [{ threadId: "thread-audit", turnId: "turn-2-audit" }]);
      assert.deepEqual(await agent.turn({ text: "after" }), { text: "echo after", cursor: "turn-3" });
    }
  });
}

test("a later user turn continues after a follow-up to an existing subagent", async (t) => {
  const f = fixture(t);
  const { agent } = await session(t, f);
  assert.equal((await agent.turn({ text: "late-subagent-v2" })).cursor, "turn-2");
  assert.deepEqual(await agent.turn({ text: "recheck-subagent" }),
    { text: "The tests passed.", progress: "WAITING", cursor: "turn-4" });
});

test("a failed parent ends while its subagent is still working", { timeout: 5000 }, async (t) => {
  const f = fixture(t);
  const { agent } = await session(t, f);
  assert.deepEqual(await agent.turn({ text: "failed-parent" }), { text: "WAITING", error: "Parent failed.", cursor: "turn-1" });
  assert.equal(f.requests("turn/start").length, 1);
});

test("the context window comes from thread/tokenUsage/updated: the last call's total against the model window", async (t) => {
  const fake = host();
  const usages = [];
  fake.contextUsage = (value) => usages.push(value);
  fake.contextCompaction = (afterTokens) => usages.push({ compacted: afterTokens });
  const { agent } = await session(t, fixture(t), { host: fake });
  assert.deepEqual(await agent.turn({ text: "usage" }), { text: "Counted.", cursor: "turn-1" });
  await new Promise((resolve) => setTimeout(resolve, 50));
  // Another thread's usage and usage after the turn are dropped, as T3 Code reads usage only for its running turn. A
  // finished compaction carries no count.
  assert.deepEqual(usages, [{ usedTokens: 45_000, maxTokens: 258_400 }, { compacted: undefined }, { usedTokens: 12_000 }]);

  assert.deepEqual(codexContextUsage({ last: { inputTokens: 300, outputTokens: 20 }, modelContextWindow: 0 }),
    { usedTokens: 320 });
  assert.equal(codexContextUsage({ total: { totalTokens: 5 } }), undefined);
  assert.equal(codexContextUsage(null), undefined);
});

async function session(t, f, options = {}) {
  const fake = options.host ?? host();
  const agent = await open({
    cwd: f.cwd, model: "gpt-test", permission: "supervised", mcp, runtime: f.runtime, host: fake, ...options,
  });
  t.after(() => agent.close());
  return { agent, host: fake };
}

test("Codex's background terminals reach the app after the turn, and Stop on background work cleans them", async (t) => {
  const f = fixture(t);
  const fake = host();
  const reports = [];
  let reported;
  fake.backgroundTasks = (tasks) => {
    reports.push(tasks);
    reported?.();
  };
  const { agent } = await session(t, f, { host: fake });
  const listed = new Promise((resolve) => { reported = resolve; });
  assert.deepEqual(await agent.turn({ text: "serve" }), { text: "The dev server runs in the background.", cursor: "turn-1" });
  await listed;
  assert.equal(reports.length, 1);
  const [server] = reports[0];
  assert.ok(server.startedAt > 0);
  assert.deepEqual({ ...server, startedAt: 0 },
    { id: "proc-1", kind: "command", label: "npm run dev", startedAt: 0, command: "npm run dev" });
  assert.deepEqual(f.requests("thread/backgroundTerminals/list").map((request) => request.params),
    [{ threadId: "thread-new", limit: 50 }]);

  assert.equal(await agent.stopBackgroundWork(), true);
  assert.deepEqual(f.requests("thread/backgroundTerminals/clean").map((request) => request.params), [{ threadId: "thread-new" }]);
  assert.deepEqual(reports.at(-1), []);
});

test("Codex reports a background command and lets the app stop it in the turn that started it", async (t) => {
  const fake = host();
  let tasks = [];
  fake.backgroundTasks = (value) => { tasks = value; };
  const { agent } = await session(t, fixture(t), { host: fake });
  const result = agent.turn({ text: "serve-and-wait" });
  await t.waitFor(() => assert.deepEqual(tasks.map((task) => task.command), ["npm run dev"]), { timeout: 8000 });
  assert.equal(await agent.stopBackgroundWork(), true);
  assert.deepEqual(tasks, []);
  assert.equal(await agent.steer({ text: "continue" }), true);
  assert.deepEqual(await result, { text: "Continuing.", cursor: "turn-1" });
});

test("Stop on background work cleans Codex's terminals while a turn runs", async (t) => {
  const f = fixture(t);
  const fake = host();
  const reports = [];
  fake.backgroundTasks = (tasks) => reports.push(tasks);
  const { agent } = await session(t, f, { host: fake });
  assert.deepEqual(await agent.turn({ text: "serve" }), { text: "The dev server runs in the background.", cursor: "turn-1" });

  const controller = new AbortController();
  let cleaned;
  const result = agent.turn({
    text: "wait", signal: controller.signal,
    onText: (value) => {
      if (value === "partial") {
        cleaned = agent.stopBackgroundWork();
        controller.abort();
      }
    },
  });
  assert.deepEqual(await result, { text: "partial", cursor: "turn-2" });
  assert.equal(await cleaned, true);
  assert.deepEqual(f.requests("thread/backgroundTerminals/clean").map((request) => request.params),
    [{ threadId: "thread-new" }]);
  assert.deepEqual(reports.at(-1), []);
});

test("a Codex without the background terminals API shows none and is not asked again", async (t) => {
  const f = fixture(t, { CODEX_FIXTURE_TERMINALS: "unsupported" });
  const fake = host();
  const reports = [];
  fake.backgroundTasks = (tasks) => reports.push(tasks);
  const { agent } = await session(t, f, { host: fake });
  await agent.turn({ text: "serve" });
  await agent.turn({ text: "again" });
  await new Promise((resolve) => setTimeout(resolve, 50));
  assert.deepEqual(reports, []);
  assert.equal(f.requests("thread/backgroundTerminals/list").length, 1);
  assert.equal(await agent.stopBackgroundWork(), false);
});

test("Codex polls an empty list during a turn, and keeps tracking its terminals until they exit", async () => {
  const timers = [];
  const reports = [];
  let active = true;
  let listed = [];
  let clock = 1_000;
  const terminals = codexBackgroundTerminals({
    read: async () => listed, report: (tasks) => reports.push(tasks), clock: () => clock,
    isTurnActive: () => active, schedule: (run) => timers.push(run), cancel: () => {},
  });
  terminals.schedulePoll();
  timers.shift()();
  await new Promise(setImmediate);
  assert.deepEqual(reports, []);
  assert.equal(timers.length, 1, "an empty list can gain a terminal later in the same turn");
  listed = [{ processId: "a", command: "npm run dev" }];
  timers.shift()();
  await new Promise(setImmediate);
  assert.deepEqual(reports, [[{ id: "a", kind: "command", label: "npm run dev", startedAt: 1_000, command: "npm run dev" }]]);
  assert.equal(timers.length, 1);
  active = false;
  clock = 2_000;
  listed = [{ processId: "a", command: "npm run dev" }, { processId: "b", command: "" }, { processId: "" }];
  timers.shift()();
  await new Promise(setImmediate);
  assert.deepEqual(reports.at(-1), [
    { id: "a", kind: "command", label: "npm run dev", startedAt: 1_000, command: "npm run dev" },
    { id: "b", kind: "command", label: "", startedAt: 2_000 },
  ]);
  listed = [];
  timers.shift()();
  await new Promise(setImmediate);
  assert.deepEqual(reports.at(-1), []);
  assert.equal(timers.length, 0, "with none running, nothing is read until the next turn");
});

test("a refresh after Stop observes the clean even if a poll started earlier", async (t) => {
  const server = [{ processId: "a", command: "npm run dev" }];
  let listed = server;
  let tasks;
  const terminals = codexBackgroundTerminals({ read: () => listed, report: (value) => { tasks = value; } });
  t.after(() => terminals.stop());
  await terminals.refresh();
  assert.deepEqual(tasks.map((task) => task.id), ["a"]);

  const pending = Promise.withResolvers();
  listed = pending.promise;
  const poll = terminals.refresh();
  listed = [];
  const cleaned = terminals.refresh();
  pending.resolve(server);
  await Promise.all([poll, cleaned]);
  assert.deepEqual(tasks, []);
});

test("permission modes map to Codex's approval policy, reviewer and sandbox", () => {
  assert.deepEqual(turnPermissions("supervised"),
    { approvalPolicy: "untrusted", approvalsReviewer: "user", sandboxPolicy: { type: "readOnly" } });
  assert.deepEqual(turnPermissions("autoAcceptEdits"),
    { approvalPolicy: "on-request", approvalsReviewer: "user", sandboxPolicy: { type: "workspaceWrite" } });
  assert.deepEqual(turnPermissions("auto"),
    { approvalPolicy: "on-request", approvalsReviewer: "auto_review", sandboxPolicy: { type: "workspaceWrite" } });
  assert.deepEqual(turnPermissions("fullAccess"), {
    approvalPolicy: { granular: {
      mcp_elicitations: true, request_permissions: false, rules: false, sandbox_approval: false, skill_approval: false,
    } },
    approvalsReviewer: "user",
    sandboxPolicy: { type: "dangerFullAccess" },
  });
  assert.throws(() => turnPermissions("readFiles"), /unknown permissions/);
});

test("a new thread starts on its first turn with tncode's MCP servers, live search and the permissions", async (t) => {
  const f = fixture(t);
  const runtime = { ...f.runtime, launchArgs: "--enable 'some feature'", home: "~/codex" };
  const { agent, host: fake } = await session(t, f, { permission: "auto", effort: "off", runtime });
  assert.equal(agent.supportsImages, true);
  assert.equal(f.requests("thread/start").length, 0);
  assert.deepEqual(fake.calls.sessions, []);

  const [start] = f.log();
  assert.deepEqual(start.argv, ["app-server", "-c", "thread_unload_delay_secs=0", "--enable", "some feature"]);
  assert.equal(start.codexHome, join(f.home, "codex"));
  const [initialize] = f.requests("initialize");
  assert.deepEqual(initialize.params, {
    clientInfo: { name: "tncode", title: "tncode", version: "1.0.0" },
    capabilities: { experimentalApi: true, optOutNotificationMethods: ["turn/diff/updated"] },
  });
  assert.equal(f.requests("initialized").length, 1);

  const texts = [];
  const activities = [];
  const result = await agent.turn({
    text: "hello there", images: [{ mimeType: "image/png", data: png }],
    onText: (value) => texts.push(value), onActivity: (value) => activities.push(value),
  });
  assert.deepEqual(result, { text: "Hello\n\nWorld", cursor: "turn-1" });
  assert.deepEqual(texts, ["Hel", "Hello", "Hello\n\nWorld"]);
  // A command shows its script without Codex's shell wrapper, unless arguments follow the script.
  assert.deepEqual(activities, ["ls -la", "web search", "web search: tncode codex", "tncode_threads/read_thread",
    "bash -lc 'a' b", "edit src/a.txt and 1 more"]);
  assert.deepEqual(fake.calls.sessions, ["thread-new"]);

  const [thread] = f.requests("thread/start");
  assertThreadParams(thread.params, { cwd: f.cwd, model: "gpt-test", config: mcpConfig });
  const [turn] = f.requests("turn/start");
  assert.deepEqual(turn.params, {
    threadId: "thread-new",
    input: [
      { type: "text", text: "hello there", text_elements: [] },
      { type: "image", url: `data:image/png;base64,${png}` },
    ],
    cwd: f.cwd, model: "gpt-test", effort: "none", summary: "auto",
    approvalPolicy: "on-request", approvalsReviewer: "auto_review", sandboxPolicy: { type: "workspaceWrite" },
  });

  // The thread is started once; later turns reuse it.
  assert.deepEqual(await agent.turn({ text: "again" }), { text: "echo again", cursor: "turn-2" });
  assert.equal(f.requests("thread/start").length, 1);
  assert.deepEqual(fake.calls.sessions, ["thread-new"]);
});

test("the folder's skills come from skills/list, and a skill typed after another currency sign reaches Codex as $",
  async (t) => {
    const f = fixture(t);
    const { agent } = await session(t, f);
    assert.deepEqual(f.requests("skills/list").map(({ params }) => params), [{ cwds: [f.cwd] }]);
    assert.deepEqual(agent.skills, [
      { name: "review", path: `${f.cwd}/.agents/skills/review/SKILL.md`, enabled: true,
        description: "Reviews every change.", scope: "repo", displayName: "Review", shortDescription: "Review the diff" },
      { name: "notes", path: "/home/.codex/skills/notes/SKILL.md", enabled: false, description: "Takes notes.",
        scope: "user" },
    ]);
    // Only the user's words change; a side chat's context and attached text stay as they are.
    await agent.turn({ text: "Context €notes\n\nhello €review\n\n€notes", mentions: { from: 16, to: 29 } });
    assert.equal(f.requests("turn/start")[0].params.input[0].text, "Context €notes\n\nhello $review\n\n€notes");
  });

test("skills/list answers for the asked folder, or for every folder it lists", () => {
  const response = { data: [
    { cwd: "/a", skills: [{ name: "one", path: "/a/one", enabled: true }, { path: "/a/nameless" }] },
    { cwd: "/b", skills: [{ name: "two", path: "/b/two", enabled: true }] },
  ] };
  assert.deepEqual(codexSkills(response, "/b").map(({ name }) => name), ["two"]);
  assert.deepEqual(codexSkills(response, "/c").map(({ name }) => name), ["one", "two"]);
  assert.deepEqual(codexSkills(undefined, "/a"), []);
  assert.equal(codexSkillMentionText("Pay $5, run £review and ¥x9"), "Pay $5, run $review and $x9");
});

test("every turn carries its permission mode, and the user's search and summary settings are kept", async (t) => {
  const f = fixture(t, { CODEX_FIXTURE_WEB_SEARCH: "cached", CODEX_FIXTURE_SUMMARY: "detailed" });
  for (const permission of ["supervised", "autoAcceptEdits", "fullAccess"]) {
    const { agent } = await session(t, f, { permission, effort: "xhigh", mcp: undefined });
    await agent.turn({ text: "ping" });
    await agent.close();
  }
  for (const thread of f.requests("thread/start")) assert.deepEqual(thread.params.config, {});
  const turns = f.requests("turn/start").map(({ params }) => params);
  const policies = turns.map(({ approvalPolicy, approvalsReviewer, sandboxPolicy }) =>
    ({ approvalPolicy, approvalsReviewer, sandboxPolicy }));
  assert.deepEqual(policies, ["supervised", "autoAcceptEdits", "fullAccess"].map(turnPermissions));
  assert.deepEqual(turns.map(({ effort, summary }) => [effort, summary]), Array(3).fill(["xhigh", "detailed"]));
});

test("tncode's addition to the system prompt follows the user's developer_instructions, and never replaces them",
  async (t) => {
    const f = fixture(t, { CODEX_FIXTURE_DEVELOPER_INSTRUCTIONS: "Answer in Japanese." });
    const { agent } = await session(t, f);
    await agent.turn({ text: "ping" });
    const instructions = f.requests("thread/start")[0].params.developerInstructions;
    assert.ok(instructions.startsWith(`Answer in Japanese.\n\n${chatInstructions}\n\n`));
    assert.match(instructions, /wait_agent/);

    // Codex takes a thread's developer instructions in place of the user's, so unread ones are left to Codex.
    const unread = fixture(t, { CODEX_FIXTURE_CONFIG_UNREADABLE: "1" });
    const other = await session(t, unread);
    await other.agent.turn({ text: "ping" });
    assert.equal(Object.hasOwn(unread.requests("thread/start")[0].params, "developerInstructions"), false);
  });

test("the thread tncode started the helper for reaches Codex's commands, as T3 Code sets it", async (t) => {
  const f = fixture(t, { T3CODE_THREAD_ID: "4F2C9A1E-0000-4000-8000-000000000001" });
  const { agent } = await session(t, f);
  await agent.turn({ text: "ping" });
  assert.deepEqual(f.requests("thread/start")[0].params.config, {
    ...mcpConfig, "shell_environment_policy.set.T3CODE_THREAD_ID": "4F2C9A1E-0000-4000-8000-000000000001",
  });
});

test("delegated Plan mode reaches Codex's collaboration settings", async (t) => {
  const f = fixture(t);
  const { agent } = await session(t, f, { interactionMode: "plan", effort: "high" });
  await agent.turn({ text: "ping" });
  assert.deepEqual(f.requests("turn/start")[0].params.collaborationMode, {
    mode: "plan",
    settings: { model: "gpt-test", reasoning_effort: "high" },
  });
});

test("a saved thread resumes without its turns, unarchiving it first when Codex archived it", async (t) => {
  const f = fixture(t, { CODEX_FIXTURE_ARCHIVED: "1" });
  const { agent, host: fake } = await session(t, f, { session: "thread-saved", model: "text-only" });
  assert.equal(agent.supportsImages, false);
  const resumes = f.requests("thread/resume").map(({ params }) => params);
  assert.equal(resumes.length, 2);
  assertThreadParams(resumes[1], { threadId: "thread-saved", excludeTurns: true, cwd: f.cwd, model: "text-only",
    config: mcpConfig });
  assert.deepEqual(f.requests("thread/unarchive").map(({ params }) => params), [{ threadId: "thread-saved" }]);
  assert.deepEqual(await agent.turn({ text: "next" }), { text: "echo next", cursor: "turn-1" });
  assert.equal(f.requests("thread/start").length, 0);
  assert.equal(f.requests("turn/start")[0].params.threadId, "thread-saved");
  assert.deepEqual(fake.calls.sessions, []);

  const busy = fixture(t);
  await assert.rejects(open({ cwd: busy.cwd, model: "gpt-test", permission: "supervised", session: "thread-busy", mcp,
    runtime: busy.runtime, host: host() }), /open in another Codex client/);
});

test("a saved thread Codex cannot resume continues in a new one, which the worker gives the history", async (t) => {
  const f = fixture(t);
  const { agent, host: fake } = await session(t, f, { session: "thread-gone" });
  assert.equal(agent.lostSession, true);
  assert.deepEqual(await agent.turn({ text: "next" }), { text: "echo next", cursor: "turn-1" });
  assert.equal(agent.lostSession, false);
  assert.equal(f.requests("thread/start").length, 1);
  assert.equal(f.requests("turn/start")[0].params.threadId, "thread-new");
  assert.deepEqual(fake.calls.sessions, ["thread-new"]);
});

test("a fresh session starts the next turn on a new Codex thread and saves it", async (t) => {
  const f = fixture(t);
  const readings = [];
  const fake = { ...host(), contextUsage: (usage) => readings.push(usage) };
  const { agent } = await session(t, f, { session: "thread-saved", host: fake });
  assert.deepEqual(await agent.turn({ text: "before" }), { text: "echo before", cursor: "turn-1" });
  await agent.freshSession();
  assert.equal(readings.at(-1), undefined);
  assert.deepEqual(await agent.turn({ text: "after" }), { text: "echo after", cursor: "turn-2" });
  assert.equal(f.requests("thread/start").length, 1);
  assert.deepEqual(f.requests("turn/start").map(({ params }) => params.threadId), ["thread-saved", "thread-new"]);
  assert.deepEqual(fake.calls.sessions, ["thread-new"]);
});

test("a fork's thread is Codex's copy of the source thread, cut after the fork's turn", async (t) => {
  const f = fixture(t, { CODEX_FIXTURE_ARCHIVED: "1" });
  const { agent, host: fake } = await session(t, f);
  // A turn the thread has gone on from is cut by its id; without one Codex is not asked.
  assert.equal(await agent.fork({ session: "thread-saved", latest: false }), false);
  assert.equal(f.requests("thread/fork").length, 0);
  assert.equal(await agent.fork({ session: "thread-saved", cursor: "turn-7", latest: false, next: "turn-8" }), true);
  // Codex refuses to read a thread archived elsewhere until it is unarchived.
  const forks = f.requests("thread/fork").map(({ params }) => params);
  assert.equal(forks.length, 2);
  assertThreadParams(forks[1], {
    threadId: "thread-saved", excludeTurns: true, lastTurnId: "turn-7", cwd: f.cwd, model: "gpt-test", config: mcpConfig,
  });
  assert.deepEqual(f.requests("thread/unarchive").map(({ params }) => params), [{ threadId: "thread-saved" }]);
  assert.deepEqual(fake.calls.sessions, ["thread-saved-fork"]);
  // The fork's turns run in the copy, which is made once.
  assert.deepEqual(await agent.turn({ text: "next" }), { text: "echo next", cursor: "turn-1" });
  assert.equal(f.requests("thread/start").length, 0);
  assert.equal(f.requests("turn/start")[0].params.threadId, "thread-saved-fork");
  assert.equal(await agent.fork({ session: "thread-saved", cursor: "turn-7", latest: false }), false);
  assert.equal(f.requests("thread/fork").length, 2);

  // A turn that is still the thread's last takes the whole thread, also when its id is unknown.
  const whole = fixture(t);
  const latest = await session(t, whole);
  assert.equal(await latest.agent.fork({ session: "thread-saved", latest: true }), true);
  const latestForks = whole.requests("thread/fork");
  assert.equal(latestForks.length, 1);
  assertThreadParams(latestForks[0].params,
    { threadId: "thread-saved", excludeTurns: true, cwd: whole.cwd, model: "gpt-test", config: mcpConfig });

  // A thread Codex no longer has leaves the fork to start a new one, which the worker gives the history.
  const gone = fixture(t);
  const lost = await session(t, gone);
  await assert.rejects(lost.agent.fork({ session: "thread-gone", cursor: "turn-7", latest: true }), /no rollout found/);
  assert.deepEqual(lost.host.calls.sessions, []);
  assert.deepEqual(await lost.agent.turn({ text: "next" }), { text: "echo next", cursor: "turn-1" });
  assert.equal(gone.requests("turn/start")[0].params.threadId, "thread-new");
});

test("command, edit and permission requests become approval cards and answer Codex", async (t) => {
  const f = fixture(t);
  const decisions = [true, false, true];
  const fake = host({ approve: () => decisions.shift() });
  const { agent } = await session(t, f, { host: fake });
  const result = await agent.turn({ text: "approve" });
  assert.deepEqual(JSON.parse(result.text), {
    command: { decision: "accept" },
    edit: { decision: "decline" },
    granted: { permissions: { fileSystem: { write: [`${f.cwd}/out`] }, network: { enabled: true } }, scope: "turn" },
    legacy: { decision: { denied: { rejection: "This client does not approve legacy requests." } } },
  });
  assert.deepEqual(fake.calls.approvals, [
    { tool: "bash", details: `rm -rf build\ncwd ${f.cwd}\n\nClean the build folder` },
    { tool: "edit", details: "update a.txt\n\n@@ -1 +1 @@\n-old\n+new" },
    { tool: "write access", details: `write ${f.cwd}/out\nnetwork\ncwd ${f.cwd}\n\nWrite the report` },
  ]);

  const declining = host({ approve: () => false });
  const second = await session(t, fixture(t), { host: declining });
  const declined = JSON.parse((await second.agent.turn({ text: "approve" })).text);
  assert.deepEqual(declined.command, { decision: "decline" });
  assert.deepEqual(declined.granted, { permissions: {}, scope: "turn" });
});

// Access for this time only: the "once" choice, and not "always allow".
const appAccepted = { action: "accept", content: { approval: "once", always: false } };

test("Full access runs commands and app access without cards but still asks about network access", async (t) => {
  const f = fixture(t);
  const fake = host({ approve: () => false });
  const { agent } = await session(t, f, { host: fake, permission: "fullAccess" });
  const approved = JSON.parse((await agent.turn({ text: "approve" })).text);
  assert.deepEqual(approved.command, { decision: "accept" });
  const app = JSON.parse((await agent.turn({ text: "app" })).text);
  assert.deepEqual(app, { response: appAccepted, page: { action: "cancel" } });
  // File changes and permission requests still come to the user; network access does too.
  assert.deepEqual(fake.calls.approvals.map(({ tool }) => tool), ["edit", "write access"]);
  const network = JSON.parse((await agent.turn({ text: "network" })).text);
  assert.deepEqual(network, { decision: "decline" });
  assert.deepEqual(fake.calls.approvals.at(-1),
    { tool: "bash", details: `curl example.com\ncwd ${f.cwd}\nnetwork https example.com` });
});

test("app access such as Computer Use asks for the named app", async (t) => {
  const f = fixture(t);
  const answers = [true, false];
  const fake = host({ approve: () => answers.shift() });
  const { agent } = await session(t, f, { host: fake });
  assert.deepEqual(JSON.parse((await agent.turn({ text: "app" })).text),
    { response: appAccepted, page: { action: "cancel" } });
  assert.deepEqual(fake.calls.approvals, [
    { tool: "Safari", details: "Allow ChatGPT to use Safari?\n\nMCP server: computer-use" },
  ]);
  assert.deepEqual(JSON.parse((await agent.turn({ text: "app" })).text),
    { response: { action: "decline" }, page: { action: "cancel" } });

  assert.deepEqual(elicitationAcceptance({ mode: "form", requestedSchema: { type: "object", properties: {} } }),
    { action: "accept", content: {} });
  assert.deepEqual(elicitationAcceptance({ mode: "form", requestedSchema: {
    type: "object", properties: { note: { type: "string" } }, required: ["note"],
  } }), { action: "cancel" });
});

test("Codex's questions go to tncode's question card and come back by question id", async (t) => {
  const f = fixture(t);
  const fake = host({ ask: () => ({ status: "answered", answers: [
    { questionID: "1", selected: ["Blue"] }, { questionID: "2", text: "Ada" },
  ] }) });
  const { agent } = await session(t, f, { host: fake });
  const controller = new AbortController();
  const result = await agent.turn({ text: "ask", signal: controller.signal });
  assert.deepEqual(JSON.parse(result.text),
    { answers: { q_color: { answers: ["Blue"] }, q_name: { answers: ["Ada"] } } });
  assert.equal(fake.calls.questions[0].signal, controller.signal);
  assert.deepEqual(fake.calls.questions[0].questions, [
    { header: "Color", prompt: "Pick one", options: [
      { label: "Red", description: "warm" }, { label: "Blue", description: "cool" },
    ] },
    { header: "Question", prompt: "Your name?", options: [] },
  ]);

  const dismissed = await session(t, fixture(t), { host: host() });
  assert.deepEqual(JSON.parse((await dismissed.agent.turn({ text: "ask" })).text), { answers: {} });
});

test("stopping interrupts the Codex turn and keeps the reply so far", async (t) => {
  const f = fixture(t);
  const { agent } = await session(t, f);
  const controller = new AbortController();
  const result = agent.turn({
    text: "wait", signal: controller.signal,
    onText: (value) => { if (value === "partial") controller.abort(); },
  });
  assert.deepEqual(await result, { text: "partial", cursor: "turn-1" });
  assert.deepEqual(f.requests("turn/interrupt").map(({ params }) => params),
    [{ threadId: "thread-new", turnId: "turn-1" }]);
  // The thread takes the next message.
  assert.deepEqual(await agent.turn({ text: "after" }), { text: "echo after", cursor: "turn-2" });
});

test("steering adds input to the running turn, and is refused once the turn ends", async (t) => {
  const f = fixture(t);
  const { agent } = await session(t, f);
  let steered;
  const result = agent.turn({
    text: "steer",
    onText: (value) => { if (value === "working") steered = agent.steer({ text: "also this", images: [] }); },
  });
  assert.deepEqual(await result, { text: "working + also this", cursor: "turn-1" });
  assert.equal(await steered, true);
  assert.deepEqual(f.requests("turn/steer").map(({ params }) => params), [{
    threadId: "thread-new", expectedTurnId: "turn-1", input: [{ type: "text", text: "also this", text_elements: [] }],
  }]);
  assert.equal(await agent.steer({ text: "late" }), false);
});

test("a message still streaming when the steer lands keeps the rest of its text", async (t) => {
  const { agent } = await session(t, fixture(t));
  const beforeSteer = [];
  let steered;
  const result = await agent.turn({
    text: "steer",
    onText: (text) => {
      if (text === "working") steered = agent.steer({
        text: "follow-up", onAccepted: (prefix) => { beforeSteer.push(prefix); return true; },
      });
    },
  });
  assert.equal(await steered, true);
  assert.deepEqual(beforeSteer, ["working"]);
  assert.equal(result.text, " + follow-up");
});

test("a failed turn reports Codex's error with the reply so far", async (t) => {
  const f = fixture(t);
  const { agent } = await session(t, f);
  assert.deepEqual(await agent.turn({ text: "fail" }), { text: "Partly done", cursor: "turn-1", error: "Quota exceeded" });
});

test("status reports the version, account and models without starting a turn", async (t) => {
  const f = fixture(t, { CODEX_FIXTURE_ACCOUNT: "chatgpt" });
  const reading = await status({ runtime: f.runtime, cwd: f.cwd });
  assert.deepEqual(reading, {
    installed: true,
    version: "9.9.9",
    // Settings › Providers builds an added account's sign-in command from the program found.
    executablePath: f.binaryPath,
    auth: "authenticated",
    authLabel: "ChatGPT Pro 200 Subscription",
    supportsLimits: true,
    models: [
      { id: "gpt-test", name: "GPT-Test-Codex", efforts: ["off", "low", "medium", "high", "xhigh", "max", "ultra", "persistent"],
        defaultEffort: "medium", isDefault: true, options: [
          { id: "serviceTier", label: "Service Tier", type: "select", currentValue: "default", options: [
            { id: "default", label: "Standard" },
            { id: "priority", label: "Fast", description: "2x speed, increased usage" },
            { id: "ultrafast", label: "Ultrafast", description: "Even faster, more expensive" },
          ] },
          { id: "cyberAccessProgram", label: "Cyber Access", type: "select", currentValue: "standard", options: [
            { id: "standard", label: "Standard" }, { id: "daybreakBlue", label: "Daybreak Blue" },
          ] },
        ] },
      { id: "text-only", name: "Text Only", efforts: ["ultra"], defaultEffort: "ultra", options: [
        { id: "serviceTier", label: "Service Tier", type: "select", currentValue: "default",
          options: [{ id: "default", label: "Standard" }, { id: "fast", label: "Fast" }] },
      ] },
    ],
  });
  assert.deepEqual(f.log().filter(({ method }) => method).map(({ method }) => method),
    ["initialize", "initialized", "account/read", "model/list", "config/read", "model/list"]);
  assert.deepEqual(f.requests("account/read")[0].params, { refreshToken: false });
  // The app-server is gone by the time status returns.
  assert.throws(() => process.kill(f.log()[0].pid, 0), { code: "ESRCH" });
  assertPublishedStatus("codex", f.runtime, reading);

  const slow = fixture(t, { CODEX_FIXTURE_ACCOUNT: "chatgpt", CODEX_FIXTURE_MODELS: "fail" });
  assert.deepEqual(await status({ runtime: slow.runtime, cwd: slow.cwd }), {
    installed: true, version: "9.9.9", executablePath: slow.binaryPath, auth: "authenticated",
    authLabel: "ChatGPT Pro 200 Subscription", supportsLimits: true, models: [],
    error: "Codex did not return its model catalog in time.",
  });

  const key = fixture(t, { CODEX_FIXTURE_ACCOUNT: "apiKey" });
  const withKey = await status({ runtime: key.runtime, cwd: key.cwd });
  assert.equal(withKey.authLabel, "OpenAI API Key");
  assert.equal(withKey.auth, "authenticated");
  assert.equal(withKey.supportsLimits, false);

  const science = fixture(t, { CODEX_FIXTURE_ACCOUNT: "chatgpt", CODEX_FIXTURE_PLAN: "sci_plus" });
  assert.equal((await status({ runtime: science.runtime, cwd: science.cwd })).supportsLimits, true);
});

test("readLimits reads the Codex bucket from the configured home without starting a thread", async (t) => {
  const primary = { usedPercent: 0, windowDurationMins: 300, resetsAt: 1770000000 };
  const codex = { limitId: "codex", planType: "plus", primary, secondary: { usedPercent: 97, windowDurationMins: 10080 } };
  const f = fixture(t, {
    CODEX_FIXTURE_ACCOUNT: "chatgpt",
    CODEX_FIXTURE_RATE_LIMITS: JSON.stringify({ rateLimitsByLimitId: { codex }, rateLimits: codex }),
  });
  const runtime = { ...f.runtime, home: "~/work", launchArgs: "--profile work" };
  assert.deepEqual(await readLimits({ runtime, cwd: f.cwd }), {
    plan: "plus", windows: [
      { id: "primary", kind: "session", usedPercent: 0, windowMinutes: 300, resetsAt: "2026-02-02T02:40:00.000Z" },
      { id: "secondary", kind: "weekly", usedPercent: 97, windowMinutes: 10080 },
    ],
  });
  const [start, ...messages] = f.log();
  assert.equal(start.codexHome, join(f.home, "work"));
  assert.deepEqual(start.argv.slice(-2), ["--profile", "work"]);
  assert.equal(start.cwd, realpathSync(f.cwd));
  assert.deepEqual(messages.map((message) => message.method),
    ["initialize", "initialized", "account/read", "account/rateLimits/read"]);
  assert.throws(() => process.kill(start.pid, 0), { code: "ESRCH" });
});

test("readLimits accepts both bucket shapes and keeps missing durations unknown", async (t) => {
  const primary = { usedPercent: 13, windowDurationMins: 43200, resetsAt: null };
  const secondary = { usedPercent: 100, windowDurationMins: null };
  const snapshot = { planType: "go", primary, secondary };
  for (const response of [{ rateLimits: snapshot }, { rateLimitsByLimitId: { codex: snapshot } }]) {
    const f = fixture(t, { CODEX_FIXTURE_ACCOUNT: "chatgpt", CODEX_FIXTURE_RATE_LIMITS: JSON.stringify(response) });
    assert.deepEqual(await readLimits({ runtime: f.runtime, cwd: f.cwd }), {
      plan: "go", windows: [
        { id: "primary", kind: "monthly", usedPercent: 13, windowMinutes: 43200 },
        { id: "secondary", kind: "other", usedPercent: 100 },
      ],
    });
  }
});

test("readLimits stops on sign-out, API key accounts and failed usage reads", async (t) => {
  for (const [account, expected] of [["", "signed_out"], ["apiKey", "unavailable"]]) {
    const f = fixture(t, { CODEX_FIXTURE_ACCOUNT: account });
    assert.deepEqual(await readLimits({ runtime: f.runtime, cwd: f.cwd }), { error: expected });
    assert.equal(f.requests("account/rateLimits/read").length, 0);
    assert.throws(() => process.kill(f.log()[0].pid, 0), { code: "ESRCH" });
  }
  const f = fixture(t, { CODEX_FIXTURE_ACCOUNT: "chatgpt" });
  await assert.rejects(readLimits({ runtime: f.runtime, cwd: f.cwd }), { code: "rpc_error" });
  assert.throws(() => process.kill(f.log()[0].pid, 0), { code: "ESRCH" });
});

test("a speed or Daybreak set in the user's Codex config is the models' default when they offer it", async (t) => {
  const defaults = (models, id) => models.map(({ options }) => options.find((option) => option.id === id)?.currentValue);
  const f = fixture(t, { CODEX_FIXTURE_ACCOUNT: "chatgpt", CODEX_FIXTURE_SERVICE_TIER: "fast", CODEX_FIXTURE_DAYBREAK: "1" });
  const { models } = await status({ runtime: f.runtime, cwd: f.cwd });
  // "fast" in the config also names Codex's "priority" tier.
  assert.deepEqual(defaults(models, "serviceTier"), ["priority", "fast"]);
  assert.deepEqual(defaults(models, "cyberAccessProgram"), ["daybreakBlue", undefined]);

  const ultra = fixture(t, { CODEX_FIXTURE_ACCOUNT: "chatgpt", CODEX_FIXTURE_SERVICE_TIER: "ultrafast" });
  assert.deepEqual(defaults((await status({ runtime: ultra.runtime, cwd: ultra.cwd })).models, "serviceTier"),
    ["ultrafast", "default"]);
});

test("the chosen speed and cyber access program go with every turn when the model offers them", async (t) => {
  const f = fixture(t);
  for (const [model, modelOptions] of [
    ["gpt-test", { serviceTier: "priority", cyberAccessProgram: "daybreakBlue" }],
    ["gpt-test", { serviceTier: "default" }],
    ["text-only", { serviceTier: "priority", cyberAccessProgram: "daybreakBlue" }],
    ["gpt-test", undefined],
  ]) {
    const { agent } = await session(t, f, { model, modelOptions, effort: "ultra" });
    await agent.turn({ text: "ping" });
    await agent.turn({ text: "again" });
    await agent.close();
  }
  // Standard switches a faster tier off; a value the model does not list, or no choice, sends none.
  assert.deepEqual(f.requests("turn/start").map(({ params }) => [params.serviceTier, params.cyberAccessProgram, params.effort]), [
    ["priority", "daybreakBlue", "ultra"], ["priority", "daybreakBlue", "ultra"],
    ["default", undefined, "ultra"], ["default", undefined, "ultra"],
    [undefined, undefined, "ultra"], [undefined, undefined, "ultra"],
    [undefined, undefined, "ultra"], [undefined, undefined, "ultra"],
  ]);
});

test("Persistent is sent for a model that advertises it in normal and Plan turns", async (t) => {
  const f = fixture(t);
  for (const [model, interactionMode] of [
    ["gpt-test", undefined], ["gpt-test", "plan"], ["text-only", "plan"],
  ]) {
    const { agent } = await session(t, f, { model, interactionMode, effort: "persistent" });
    await agent.turn({ text: "ping" });
    await agent.close();
  }
  assert.deepEqual(f.requests("turn/start").map(({ params }) => [params.effort, params.collaborationMode]), [
    ["persistent", undefined],
    ["persistent", { mode: "plan", settings: { model: "gpt-test", reasoning_effort: "persistent" } }],
    [undefined, { mode: "plan", settings: { model: "text-only" } }],
  ]);
});

test("Persistent is omitted when the Codex model catalog is unavailable", async (t) => {
  const f = fixture(t, { CODEX_FIXTURE_MODELS: "fail" });
  const { agent } = await session(t, f, { effort: "persistent" });
  await agent.turn({ text: "ping" });
  assert.equal(f.requests("turn/start")[0].params.effort, undefined);
});

test("status says how to sign in when Codex needs an OpenAI login", async (t) => {
  const f = fixture(t);
  assert.deepEqual(await status({ runtime: f.runtime, cwd: f.cwd }), {
    installed: true, version: "9.9.9", executablePath: f.binaryPath, auth: "unauthenticated", models: [],
    error: "Codex CLI is not authenticated. Run `codex login` and try again.",
  });
  const withHome = await status({ runtime: { ...f.runtime, home: "/tmp/codex work" }, cwd: f.cwd });
  assert.equal(withHome.error,
    'Codex CLI is not authenticated. Run `codex login` with CODEX_HOME set to "/tmp/codex work" and try again.');
  assert.equal(f.requests("model/list").length, 0);
});

test("status reports a missing Codex CLI", async (t) => {
  const f = fixture(t);
  const runtime = { ...f.runtime, binaryPath: join(f.root, "missing", "codex") };
  assert.deepEqual(await status({ runtime, cwd: f.cwd }), {
    installed: false, auth: "unknown", models: [], error: "The configured Codex CLI executable is unavailable.",
  });
  await assert.rejects(open({ cwd: f.cwd, model: "gpt-test", permission: "supervised", mcp, runtime, host: host() }),
    /executable is unavailable/);
});

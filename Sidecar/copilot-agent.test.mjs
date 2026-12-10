import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { setTimeout as delay } from "node:timers/promises";
import { chatInstructions } from "./chat-instructions.mjs";
import { copilotContextUsage, open, permissionDisposition, readLimits, signInMessage, status } from "./copilot-agent.mjs";
import { assertPublishedStatus } from "./fixtures/agent-status.mjs";

const png = Buffer.from("89504e470d0a1a0a0000000d49484452", "hex").toString("base64");
const mcp = [
  { name: "tncode_threads", type: "http", url: "http://127.0.0.1:4100/mcp", headers: { Authorization: "Bearer secret" } },
  { name: "tncode_visualize", type: "http", url: "http://127.0.0.1:4101/mcp", headers: { Authorization: "Bearer other" } },
];
const mcpEntries = [
  { type: "http", name: "tncode_threads", url: mcp[0].url, headers: [{ name: "Authorization", value: "Bearer secret" }] },
  { type: "http", name: "tncode_visualize", url: mcp[1].url, headers: [{ name: "Authorization", value: "Bearer other" }] },
];

// A fake `copilot` in a fresh folder: findAgent runs only an executable outside the project and any repository.
function fakeCopilot(t, env = {}) {
  const root = mkdtempSync(join(tmpdir(), "tncode-copilot-test-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  mkdirSync(join(root, "bin"));
  const binaryPath = join(root, "bin", "copilot");
  copyFileSync(join(import.meta.dirname, "fixtures/acp-agent.mjs"), binaryPath);
  chmodSync(binaryPath, 0o755);
  const cwd = join(root, "project");
  mkdirSync(cwd);
  const logFile = join(root, "messages.jsonl");
  const runtime = {
    binaryPath,
    launchArgs: "",
    env: { HOME: root, PATH: `${dirname(process.execPath)}:/usr/bin:/bin`, FAKE_ACP_LOG: logFile, ...env },
  };
  const messages = () => existsSync(logFile)
    ? readFileSync(logFile, "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line)) : [];
  return {
    root, cwd, runtime, messages,
    params: (method) => messages().filter((message) => message.method === method).map(({ params }) => params),
    pids: () => messages().filter((message) => message.pid).map(({ pid }) => pid),
  };
}

function fakeHost({ approve = async () => true } = {}) {
  const seen = { saved: [], notices: [], cards: [] };
  return {
    seen,
    host: {
      saveSession: (id) => seen.saved.push(id),
      approve: async (card) => {
        seen.cards.push(card);
        return approve(card);
      },
      ask: async () => ({ status: "cancelled" }),
      notice: (level, text) => seen.notices.push([level, text]),
    },
  };
}

async function openCopilot(t, fake, { host = fakeHost().host, ...options } = {}) {
  const agent = await open({
    cwd: fake.cwd, model: "gpt-5.3-codex", permission: "supervised", mcp, runtime: fake.runtime, host, ...options,
  });
  t.after(() => agent.close());
  return agent;
}

async function turn(agent, text, { images = [], signal = new AbortController().signal, onText } = {}) {
  const texts = [];
  const activities = [];
  const result = await agent.turn({
    text, images, signal,
    onText: (value) => {
      texts.push(value);
      onText?.(value);
    },
    onActivity: (label) => activities.push(label),
  });
  return { ...result, texts, activities };
}

const alive = (pid) => {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
};

test("a new thread starts a Copilot session with tncode's MCP servers, its model and effort, and streams the reply", async (t) => {
  const fake = fakeCopilot(t);
  const { seen, host } = fakeHost();
  const agent = await openCopilot(t, fake, { effort: "high", host, runtime: { ...fake.runtime, launchArgs: "--log-level 'debug'" } });
  assert.deepEqual(seen.saved, ["fake-session-1"]);
  assert.equal(agent.supportsImages, true);
  assert.equal(agent.steer, undefined);

  const [started] = fake.messages();
  assert.deepEqual(started.argv, ["--acp", "--log-level", "debug"]);
  assert.equal(started.cwd, realpathSync(fake.cwd));
  const [init] = fake.params("initialize");
  assert.equal(init.protocolVersion, 1);
  assert.deepEqual(init.clientInfo, { name: "tncode", version: "1.0.0" });
  assert.deepEqual(init.clientCapabilities.fs, { readTextFile: false, writeTextFile: false });
  assert.equal(init.clientCapabilities.terminal, false);
  const events = init.clientCapabilities._meta["github.com/copilot"].events;
  for (const name of ["assistant.message_delta", "session.compaction_complete", "tool.execution_start"]) {
    assert.ok(events.includes(name), name);
  }
  assert.deepEqual(fake.params("session/new"), [{ cwd: fake.cwd, mcpServers: mcpEntries }]);
  // The model first, then the effort it lists; Copilot's own mode stays as it is.
  assert.deepEqual(fake.params("session/set_config_option"), [
    { sessionId: "fake-session-1", configId: "model", value: "gpt-5.3-codex" },
    { sessionId: "fake-session-1", configId: "reasoning_effort", value: "high" },
  ]);

  const reply = await turn(agent, "hello there", { images: [{ mimeType: "image/png", data: png }] });
  assert.equal(reply.error, undefined);
  // A subagent's text is not part of the reply, and nothing Copilot said before the turn is either.
  assert.equal(reply.text, "Hello [gpt-5.3-codex high images=image/png]");
  assert.deepEqual(reply.texts, ["Hel", "Hello", "Hello [gpt-5.3-codex high images=image/png]"]);
  // A subagent's tool call belongs to its own thread, not the parent's activity.
  assert.deepEqual(reply.activities, ["Read README.md"]);
  // What tncode adds to the system prompt comes after the user's message, which Copilot reads first.
  assert.deepEqual(fake.params("session/prompt"), [{
    sessionId: "fake-session-1",
    prompt: [
      { type: "text", text: "hello there" }, { type: "image", data: png, mimeType: "image/png" },
      { type: "text", text: chatInstructions },
    ],
  }]);

  const [pid] = fake.pids();
  await agent.close();
  assert.equal(alive(pid), false);
});

test("the model is always set, an effort the model lacks is left alone, and an unknown model keeps Copilot's", async (t) => {
  // session/new names a built-in default (github/copilot-cli#5363), so even the "current" model is set.
  const current = fakeCopilot(t);
  await openCopilot(t, current, { model: "claude-sonnet-5.5" });
  assert.deepEqual(current.params("session/set_config_option").map(({ configId, value }) => [configId, value]),
    [["model", "claude-sonnet-5.5"]]);

  const auto = fakeCopilot(t);
  await openCopilot(t, auto, { model: "auto", effort: "high" });
  assert.deepEqual(auto.params("session/set_config_option").map(({ configId, value }) => [configId, value]), [["model", "auto"]]);

  const unknown = fakeCopilot(t);
  const { seen, host } = fakeHost();
  await openCopilot(t, unknown, { model: "retired-model", effort: "low", host });
  assert.deepEqual(unknown.params("session/set_config_option").map(({ configId, value }) => [configId, value]),
    [["reasoning_effort", "low"]]);
  assert.deepEqual(seen.notices, [["warning", "GitHub Copilot does not offer retired-model, so it uses its default model."]]);
});

test("an existing thread loads its Copilot session without its replay, and a failed load starts a new one for the history", async (t) => {
  const fake = fakeCopilot(t);
  const { seen, host } = fakeHost();
  const agent = await openCopilot(t, fake, { session: "saved-1", host });
  assert.deepEqual(fake.params("session/load"), [{ sessionId: "saved-1", cwd: fake.cwd, mcpServers: mcpEntries }]);
  assert.deepEqual(fake.params("session/new"), []);
  assert.deepEqual(seen.saved, []);
  assert.deepEqual(fake.params("session/set_config_option")[0], { sessionId: "saved-1", configId: "model", value: "gpt-5.3-codex" });
  const reply = await turn(agent, "say hi");
  assert.deepEqual([reply.text, reply.error], ["ok", undefined]);

  assert.equal(agent.lostSession, false);

  // As T3 Code's resume fallback, the new session's first prompt carries the thread's history from the worker.
  const failing = fakeCopilot(t, { FAKE_ACP_LOAD: "fail" });
  const other = fakeHost();
  const recovered = await openCopilot(t, failing, { session: "gone-1", host: other.host });
  assert.equal(failing.params("session/load").length, 1);
  assert.equal(failing.params("session/new").length, 1);
  assert.deepEqual(other.seen.saved, ["fake-session-1"]);
  assert.deepEqual(other.seen.notices, []);
  assert.equal(recovered.lostSession, true);
  await recovered.prepare();
  assert.equal(failing.params("session/new").length, 1, "an open session needs no start before the turn");
  assert.equal((await turn(recovered, "say hi")).text, "ok");
  assert.equal(recovered.lostSession, false);
});

test("a fresh session restarts Copilot on a new session for the next turn", async (t) => {
  const fake = fakeCopilot(t);
  const { seen, host } = fakeHost();
  const readings = [];
  host.contextUsage = (usage) => readings.push(usage);
  const agent = await openCopilot(t, fake, { session: "saved-1", host });
  assert.equal((await turn(agent, "say hi")).text, "ok");
  await agent.freshSession();
  assert.equal(readings.at(-1), undefined);
  // The worker's prepare starts the new session before the turn's prompt is put together.
  await agent.prepare();
  assert.equal(fake.params("session/new").length, 1);
  assert.equal(agent.lostSession, false);
  assert.equal((await turn(agent, "say hi")).text, "ok");
  assert.equal(fake.params("session/load").length, 1);
  assert.equal(fake.params("session/new").length, 1);
  assert.deepEqual(seen.saved, ["fake-session-1"]);
  assert.deepEqual(fake.params("session/prompt").map(({ sessionId }) => sessionId), ["saved-1", "fake-session-1"]);
});

test("images go only to a Copilot that takes them", async (t) => {
  const fake = fakeCopilot(t, { FAKE_ACP_IMAGES: "0" });
  const agent = await openCopilot(t, fake);
  assert.equal(agent.supportsImages, false);
  const reply = await turn(agent, "hello", { images: [{ mimeType: "image/png", data: png }] });
  assert.equal(reply.text, "Hello [gpt-5.3-codex medium images=]");
  assert.deepEqual(fake.params("session/prompt")[0].prompt,
    [{ type: "text", text: "hello" }, { type: "text", text: chatInstructions }]);
});

test("tncode's addition to the system prompt goes once to each connection and again after a compaction", async (t) => {
  const fake = fakeCopilot(t);
  const agent = await openCopilot(t, fake);
  const prompts = () => fake.params("session/prompt").map(({ prompt }) => prompt.map(({ text }) => text));
  // A slash command stays as Copilot reads it, and the next message carries the addition instead.
  await turn(agent, "/compact");
  await turn(agent, "say hi");
  await turn(agent, "say more");
  assert.deepEqual(prompts(), [["/compact"], ["say hi", chatInstructions], ["say more"]]);

  // Compacting drops it from what Copilot keeps of the session, whether the user or Copilot compacted it.
  await turn(agent, "/compact");
  await turn(agent, "after compact");
  await turn(agent, "compacted");
  await turn(agent, "after auto compact");
  await turn(agent, "and then");
  assert.deepEqual(prompts().slice(3), [
    ["/compact"], ["after compact", chatInstructions], ["compacted"], ["after auto compact", chatInstructions],
    ["and then"],
  ]);

  // A connection that reloads the session sends it again.
  await turn(agent, "lost");
  await turn(agent, "again");
  assert.deepEqual(prompts().slice(-2), [["lost"], ["again", chatInstructions]]);
});

test("permission requests follow the thread's permission mode", async (t) => {
  const expected = {
    // [word, card tool or undefined when allowed without a card, outcome]
    supervised: [["run", "bash", "allow-once"], ["edit", "edit", "allow-once"], ["read", undefined, "allow-once"],
      ["fetch", "fetch", "allow-once"]],
    autoAcceptEdits: [["run", "bash", "allow-once"], ["edit", undefined, "allow-once"], ["read", undefined, "allow-once"]],
    fullAccess: [["run", undefined, "allow-once"], ["edit", undefined, "allow-once"], ["fetch", undefined, "allow-once"]],
  };
  for (const [permission, cases] of Object.entries(expected)) {
    const fake = fakeCopilot(t);
    const { seen, host } = fakeHost();
    const agent = await openCopilot(t, fake, { permission, host });
    for (const [word, tool, outcome] of cases) {
      seen.cards.length = 0;
      const reply = await turn(agent, word);
      assert.equal(reply.text, `outcome=${outcome}`, `${permission} ${word}`);
      assert.deepEqual(seen.cards.map((card) => card.tool), tool ? [tool] : [], `${permission} ${word}`);
    }
  }

  // The card shows what Copilot asks about; declining rejects once, and an agent without reject_once is cancelled.
  const fake = fakeCopilot(t);
  let answer = false;
  const { seen, host } = fakeHost({ approve: async () => answer });
  const agent = await openCopilot(t, fake, { host });
  assert.equal((await turn(agent, "run")).text, "outcome=reject-once");
  assert.deepEqual(seen.cards.at(-1), { tool: "bash", details: "List files\nls -la" });
  assert.equal((await turn(agent, "edit")).text, "outcome=reject-once");
  assert.deepEqual(seen.cards.at(-1), { tool: "edit", details: "Edit notes.txt\n/tmp/notes.txt" });
  assert.equal((await turn(agent, "always")).text, "outcome=cancelled");
  answer = true;
  assert.equal((await turn(agent, "always")).text, "outcome=allow-always");

  // Parallel requests get one card at a time.
  let showing = 0;
  let most = 0;
  const parallel = fakeHost({
    approve: async () => {
      most = Math.max(most, ++showing);
      await new Promise((resolve) => setTimeout(resolve, 20));
      showing -= 1;
      return true;
    },
  });
  const both = await openCopilot(t, fakeCopilot(t), { host: parallel.host });
  assert.equal((await turn(both, "two")).text, "allow-once,allow-once");
  assert.deepEqual(parallel.seen.cards.map(({ details }) => details), ["Run a\necho a", "Run b\necho b"]);
  assert.equal(most, 1);
});

test("Auto enables Copilot Assisted and asks about every remaining ACP request", async (t) => {
  for (const session of [undefined, "saved-1"]) {
    const fake = fakeCopilot(t, session ? { FAKE_ACP_ALLOW_ALL: "on" } : {});
    const { seen, host } = fakeHost({ approve: async (card) => card.tool === "bash" });
    const agent = await openCopilot(t, fake, { permission: "auto", session, host, modelOptions: { allow_all: "on" } });
    assert.deepEqual(fake.params("session/set_config_option").filter(({ configId }) => configId === "allow_all"),
      [{ sessionId: session ?? "fake-session-1", configId: "allow_all", value: "auto" }]);
    assert.equal((await turn(agent, "edit")).text, "outcome=provider-approved");
    assert.deepEqual(seen.cards, []);
    assert.equal((await turn(agent, "run")).text, "outcome=allow-once");
    assert.equal((await turn(agent, "read")).text, "outcome=reject-once");
    assert.deepEqual(seen.cards, [
      { tool: "bash", details: "List files\nls -la" },
      { tool: "read", details: "Read notes.txt" },
    ]);
  }
});

test("Auto uses Manual when Copilot's ACP cannot enable Assisted", async (t) => {
  for (const env of [
    { FAKE_ACP_PERMISSIONS: "missing" },
    { FAKE_ACP_PERMISSIONS: "legacy", FAKE_ACP_ALLOW_ALL: "on" },
    { FAKE_ACP_REJECT_PERMISSION: "auto", FAKE_ACP_ALLOW_ALL: "on" },
  ]) {
    const fake = fakeCopilot(t, env);
    const { seen, host } = fakeHost({ approve: async () => false });
    const agent = await openCopilot(t, fake, { permission: "auto", host, modelOptions: { allow_all: "on" } });
    assert.equal((await turn(agent, "edit")).text, "outcome=reject-once");
    assert.equal((await turn(agent, "read")).text, "outcome=reject-once");
    assert.deepEqual(seen.cards.map(({ tool }) => tool), ["edit", "read"]);
    assert.match(seen.notices[0]?.[1], /using Manual permissions/);
  }
});

test("Supervised clears a saved Copilot Allow All setting before prompting", async (t) => {
  const fake = fakeCopilot(t, { FAKE_ACP_ALLOW_ALL: "on" });
  const { host } = fakeHost({ approve: async () => false });
  const agent = await openCopilot(t, fake, { session: "saved-1", host, modelOptions: { allow_all: "on" } });
  assert.equal((await turn(agent, "run")).text, "outcome=reject-once");
});

test("Copilot cannot prompt when Auto's Manual fallback leaves Allow All active", async (t) => {
  const fake = fakeCopilot(t, {
    FAKE_ACP_PERMISSIONS: "legacy", FAKE_ACP_ALLOW_ALL: "on", FAKE_ACP_REJECT_PERMISSION: "off",
  });
  await assert.rejects(openCopilot(t, fake, { permission: "auto" }), { code: "permission_mode_unavailable" });
  assert.deepEqual(fake.params("session/prompt"), []);
});

test("Stop cancels the prompt and keeps the partial reply, also while a card waits", async (t) => {
  const fake = fakeCopilot(t);
  const stop = new AbortController();
  let shown;
  const cardShown = new Promise((resolve) => { shown = resolve; });
  const { host } = fakeHost({
    // tncode's host answers a pending card with false when the turn stops.
    approve: () => {
      shown();
      return new Promise((resolve) => stop.signal.addEventListener("abort", () => resolve(false), { once: true }));
    },
  });
  const agent = await openCopilot(t, fake, { host });
  const waiting = new AbortController();
  const reply = await turn(agent, "wait", { signal: waiting.signal, onText: () => waiting.abort() });
  assert.deepEqual([reply.text, reply.error], ["partial", undefined]);
  assert.deepEqual(fake.params("session/cancel"), [{ sessionId: "fake-session-1" }]);

  const card = turn(agent, "run", { signal: stop.signal });
  await cardShown;
  stop.abort();
  const stopped = await card;
  assert.deepEqual([stopped.text, stopped.error], ["outcome=cancelled", undefined]);
  assert.deepEqual(fake.messages().find((message) => message.id === "perm-1")?.result, { outcome: { outcome: "cancelled" } });
});

test("Copilot can finish the build after the foreground goes idle", async (t) => {
  const fake = fakeCopilot(t);
  const agent = await openCopilot(t, fake);
  const completed = await turn(agent, "async work");
  assert.deepEqual([completed.text, completed.error], ["Waiting for the build.\nBuild completed.", undefined]);
  const next = await turn(agent, "say more");
  assert.deepEqual([next.text, next.error], ["ok", undefined]);
});

test("the context window comes from ACP's usage_update: the tokens used and the window when Copilot gives one", async (t) => {
  const fake = fakeCopilot(t);
  const { host } = fakeHost();
  const usages = [];
  host.contextUsage = (value) => usages.push(value);
  const agent = await openCopilot(t, fake, { host });
  assert.equal((await turn(agent, "usage")).text, "counted");
  assert.deepEqual(usages, [{ usedTokens: 84_213, maxTokens: 200_000 }, { usedTokens: 90_000 }]);
  assert.equal(copilotContextUsage({ sessionUpdate: "usage_update", size: 100 }), undefined);

  // A /compact that completes stands in for the usage until Copilot reports it again, as in T3 Code's ACP adapter;
  // only the bare command counts.
  usages.length = 0;
  host.contextCompaction = (afterTokens) => usages.push({ compacted: afterTokens });
  await turn(agent, " /compact ");
  await turn(agent, "/compact keep the plan");
  assert.deepEqual(usages, [{ compacted: undefined }]);
});

test("a lost Copilot session says so and restarts Copilot on the next turn", async (t) => {
  const fake = fakeCopilot(t);
  const agent = await openCopilot(t, fake);
  const lost = await turn(agent, "lost");
  assert.equal(lost.error, "GitHub Copilot lost this session. Send the message again to restart it.");
  const [first] = fake.pids();
  const again = await turn(agent, "say again");
  assert.deepEqual([again.text, again.error], ["ok", undefined]);
  assert.equal(alive(first), false);
  assert.equal(fake.params("initialize").length, 2);
  assert.deepEqual(fake.params("session/load").map(({ sessionId }) => sessionId), ["fake-session-1"]);

  assert.equal((await turn(agent, "refuse")).error, "GitHub Copilot refused this request.");
});

test("a signed-out Copilot opens, and each turn asks the user to sign in", async (t) => {
  const fake = fakeCopilot(t, { FAKE_ACP_AUTH: "missing" });
  const agent = await openCopilot(t, fake);
  assert.equal(agent.supportsImages, true);
  const reply = await turn(agent, "hello");
  assert.deepEqual([reply.text, reply.error], ["", signInMessage]);
  assert.equal(fake.params("session/prompt").length, 0);
  assert.equal(fake.pids().filter(alive).length, 0);
});

const modeURL = (name) => `https://agentclientprotocol.com/protocol/session-modes#${name}`;
// Copilot's session options besides the model and its effort, as T3 Code lists them for each model; the empty agent
// value takes T3's id for it.
const sessionOptionsShown = [
  { id: "mode", label: "Mode", type: "select", currentValue: modeURL("agent"),
    options: ["agent", "plan", "autopilot"].map((name) => ({ id: modeURL(name), label: name })) },
  { id: "agent", label: "Agent", type: "select", currentValue: "_t3/empty", options: [
    { id: "_t3/empty", label: "Default" }, { id: "reviewer", label: "Reviewer", description: "Reviews diffs" },
  ] },
];

test("the chosen session options are set after the model and its effort, the empty value as empty", async (t) => {
  const fake = fakeCopilot(t);
  const agent = await openCopilot(t, fake, {
    effort: "high", modelOptions: { mode: modeURL("plan"), agent: "reviewer", allow_all: "on", unknown: "x" },
  });
  // A value that is already current is not sent again, and an option Copilot does not offer is left out.
  assert.deepEqual(fake.params("session/set_config_option").map(({ configId, value }) => [configId, value]),
    [["model", "gpt-5.3-codex"], ["reasoning_effort", "high"], ["mode", modeURL("plan")], ["agent", "reviewer"]]);
  await agent.close();

  const back = fakeCopilot(t);
  await openCopilot(t, back, { modelOptions: { agent: "_t3/empty" } });
  assert.deepEqual(back.params("session/set_config_option").map(({ configId }) => configId), ["model"]);
});

test("status lists Copilot's models and each model's efforts without sending a prompt", async (t) => {
  const fake = fakeCopilot(t);
  const result = await status({ runtime: fake.runtime, cwd: fake.cwd });
  assert.deepEqual(result, {
    installed: true,
    version: "1.0.117",
    auth: "authenticated",
    supportsLimits: true,
    models: [
      { id: "auto", name: "Auto", options: sessionOptionsShown },
      { id: "claude-sonnet-5.5", name: "Claude Sonnet 5.5", isDefault: true, efforts: ["low", "medium", "high", "xhigh", "max"],
        defaultEffort: "max", options: sessionOptionsShown },
      { id: "gpt-5.3-codex", name: "GPT-5.3-Codex", efforts: ["low", "medium", "high", "xhigh"], defaultEffort: "medium",
        options: sessionOptionsShown },
    ],
  });
  const [created] = fake.params("session/new");
  assert.equal(fake.params("account.getQuota").length, 0);
  assert.deepEqual(created.mcpServers, []);
  assert.notEqual(created.cwd, fake.cwd);
  assert.equal(existsSync(created.cwd), false);
  assert.equal(fake.params("session/prompt").length, 0);
  // The current model is probed first, and the session is put back on it.
  assert.deepEqual(fake.params("session/set_config_option").map(({ value }) => value),
    ["claude-sonnet-5.5", "auto", "gpt-5.3-codex", "claude-sonnet-5.5"]);
  assert.deepEqual(fake.params("session/delete"), []);
  assert.equal(fake.pids().filter(alive).length, 0);

  assertPublishedStatus("copilot", fake.runtime, result);
  const deleting = fakeCopilot(t, { FAKE_ACP_DELETE: "1" });
  assert.equal((await status({ runtime: deleting.runtime, cwd: deleting.cwd })).auth, "authenticated");
  assert.deepEqual(deleting.params("session/delete"), [{ sessionId: "fake-session-1" }]);
});

test("status tells a signed-out Copilot and a missing one apart", async (t) => {
  const signedOut = fakeCopilot(t, { FAKE_ACP_AUTH: "missing" });
  assert.deepEqual(await status({ runtime: signedOut.runtime, cwd: signedOut.cwd }),
    { installed: true, version: "1.0.117", auth: "unauthenticated", models: [], error: signInMessage });
  assert.equal(signedOut.pids().filter(alive).length, 0);

  const missing = fakeCopilot(t);
  assert.deepEqual(await status({ runtime: { ...missing.runtime, binaryPath: join(missing.root, "nowhere", "copilot") }, cwd: missing.cwd }),
    { installed: false, auth: "unknown", models: [], error: "The configured GitHub Copilot CLI executable is unavailable." });
});

test("limits read the configured CLI account over SDK stdio without starting a session", async (t) => {
  const fake = fakeCopilot(t);
  const runtime = { ...fake.runtime, home: join(fake.root, "instance"), launchArgs: "--log-dir 'custom logs'" };
  assert.deepEqual(await readLimits({ runtime, cwd: fake.cwd }), {
    windows: [{ id: "premium", kind: "monthly", usedPercent: 24.5, resetsAt: "2099-01-01T00:00:00.000Z" }],
  });
  const [launch, ...requests] = fake.messages();
  assert.equal(launch.home, runtime.home);
  assert.equal(launch.cwd, realpathSync(fake.cwd));
  assert.deepEqual(launch.argv, ["--log-dir", "custom logs", "--headless", "--no-auto-update", "--stdio"]);
  assert.deepEqual(requests.map(({ method, params }) => [method, params]), [["connect", {}], ["account.getQuota", {}]]);
  assert.equal(alive(launch.pid), false);
});

test("Copilot reports only finite chat or premium quotas and distinguishes CLI errors", async (t) => {
  const quotaSnapshots = {
    chat: { entitlementRequests: 50, remainingPercentage: 0 },
    premium_interactions: { isUnlimitedEntitlement: false, remainingPercentage: null },
  };
  const cases = [
    [{ result: { quotaSnapshots } }, { windows: [{ id: "chat", kind: "monthly", usedPercent: 100 }] }],
    [{ result: { quotaSnapshots: {} } }, { windows: [] }],
    [{ error: { code: -32603, message: "Request account.getQuota failed with message: Not authenticated. Please authenticate first." } },
      { error: "signed_out" }],
    [{ error: { code: -32603, message: "Bad credentials" } }, { error: "sign_in_again" }],
    [{ error: { code: -32601, message: "Method not found" } }, { error: "unavailable" }],
  ];
  for (const [reply, expected] of cases) {
    const fake = fakeCopilot(t, { FAKE_SDK_QUOTA: JSON.stringify(reply) });
    assert.deepEqual(await readLimits(fake), expected);
    assert.equal(fake.pids().filter(alive).length, 0);
  }
  const custom = fakeCopilot(t, { COPILOT_PROVIDER_BASE_URL: "https://example.invalid/v1" });
  assert.deepEqual(await readLimits(custom), { error: "unavailable" });
  assert.deepEqual(custom.messages(), []);
  assert.equal((await status(custom)).supportsLimits, false);
  const configured = fakeCopilot(t);
  for (const settings of [{ binaryPath: join(configured.root, "missing") }, { launchArgs: "--prompt=hello" }]) {
    assert.deepEqual(await readLimits({ cwd: configured.cwd, runtime: { ...configured.runtime, ...settings } }),
      { error: "unavailable" });
  }
  assert.deepEqual(configured.messages(), []);
});

test("a Copilot quota request times out and releases its CLI", { timeout: 15_000 }, async (t) => {
  const fake = fakeCopilot(t, { FAKE_SDK_HANG: "1" });
  assert.deepEqual(await readLimits(fake), { error: "unavailable" });
  assert.equal(fake.params("account.getQuota").length, 1);
  assert.equal(fake.pids().filter(alive).length, 0);
});

test("closing a workspace limits probe stops its CLI", { timeout: 10_000 }, async (t) => {
  for (const stop of ["disconnect", "terminate"]) {
    const fake = fakeCopilot(t, { FAKE_SDK_HANG: "1" });
    const helper = spawn(process.execPath, [join(import.meta.dirname, "agent-status.mjs")], {
      cwd: fake.cwd, env: fake.runtime.env, stdio: ["pipe", "ignore", "ignore"],
    });
    t.after(() => helper.kill());
    const closed = once(helper, "close");
    helper.stdin.write(JSON.stringify({ type: "limits", cancelOnDisconnect: true,
      agents: [{ provider: "copilot", binaryPath: fake.runtime.binaryPath }] }) + "\n");
    for (let tries = 0; tries < 200 && !fake.params("account.getQuota").length; tries++) await delay(10);
    assert.equal(fake.params("account.getQuota").length, 1);
    if (stop === "disconnect") helper.stdin.end();
    else helper.kill("SIGTERM");
    assert.deepEqual(await closed, [0, null]);
    const [pid] = fake.pids();
    for (let tries = 0; tries < 100 && alive(pid); tries++) await delay(10);
    assert.equal(alive(pid), false);
  }
});

test("Auto defers every remaining request to the user and other policies keep their allowances", () => {
  for (const permission of ["supervised", "autoAcceptEdits", "fullAccess"]) {
    for (const kind of ["read", "search", "think"]) assert.equal(permissionDisposition(permission, kind), "allow");
  }
  for (const kind of ["read", "search", "think"]) assert.equal(permissionDisposition("auto", kind), "ask");
  for (const kind of ["edit", "delete", "move", "execute", "fetch", "other"]) {
    assert.equal(permissionDisposition("supervised", kind), "ask");
    assert.equal(permissionDisposition("autoAcceptEdits", kind), ["edit", "delete", "move"].includes(kind) ? "allow" : "ask");
    assert.equal(permissionDisposition("auto", kind), "ask");
    assert.equal(permissionDisposition("fullAccess", kind), "allow");
    assert.equal(permissionDisposition("unknown", kind), "ask");
  }
});

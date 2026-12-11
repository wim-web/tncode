import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, renameSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { test } from "node:test";
import { agentMessagesFile, agentThreadFile } from "./agent-transcript.mjs";
import { agentHistoryType } from "./thread-history.mjs";
import { savedThreadMessages } from "./thread-reader.mjs";

// A started thread moves between an agent's program and Pi (thread-history.mjs): agent-worker.mjs runs a stand-in
// agent, and worker.mjs runs Pi against a local model that answers with the user's own words.

const { parseSessionEntries, SessionManager } = await import("@earendil-works/pi-coding-agent");
const pi = { parseSessionEntries, SessionManager };
const model = "switch-fixture";

/** A local OpenAI-compatible model. It keeps each request's messages and answers "pi: " and the user's words. */
async function startModel(t) {
  const requests = [];
  const server = createServer(async (request, response) => {
    const body = await new Response(request).json();
    const messages = body.messages.filter(({ role }) => role === "user" || role === "assistant")
      .map(({ role, content }) => [role, typeof content === "string" ? content : content.map((part) => part.text).join("")]);
    requests.push(messages);
    const chunk = (delta, finish = null) => response.write(`data: ${JSON.stringify({
      id: "fixture", object: "chat.completion.chunk", created: 1, model, choices: [{ index: 0, delta, finish_reason: finish }],
    })}\n\n`);
    response.writeHead(200, { "Content-Type": "text/event-stream" });
    chunk({ role: "assistant" });
    chunk({ content: "pi: " + messages.at(-1)[1].split("User message:\n").at(-1) });
    chunk({}, "stop");
    response.end("data: [DONE]\n\n");
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  t.after(() => server.close());
  return { requests, endpoint: `http://127.0.0.1:${server.address().port}/v1` };
}

function startWorker(t, home, script) {
  const child = spawn(process.execPath, [join(import.meta.dirname, script)], {
    cwd: home,
    env: {
      HOME: home, TMPDIR: home, PATH: "/usr/bin:/bin", PI_CODING_AGENT_DIR: join(home, "pi"), PI_OFFLINE: "1",
      PI_TELEMETRY: "0", TNCODE_TEST_AGENT_ADAPTER: join(import.meta.dirname, "fixtures/fake-agent.mjs"),
    },
    stdio: ["pipe", "pipe", "ignore"],
  });
  t.after(() => child.kill());
  const events = [];
  const waiters = [];
  const send = (command) => child.stdin.write(JSON.stringify(command) + "\n");
  createInterface({ input: child.stdout }).on("line", (line) => {
    const event = JSON.parse(line);
    // The local model needs no key; the worker still asks the app for one.
    if (event.type === "credential") {
      return send({ type: "credentialResult", requestID: event.requestID,
        ...(event.operation === "read" ? { key: "fixture-key" } : { exists: true }) });
    }
    const waiter = waiters.find(({ match }) => match(event));
    if (!waiter) return events.push(event);
    waiters.splice(waiters.indexOf(waiter), 1);
    waiter.resolve(event);
  });
  const exited = new Promise((resolve) => child.once("exit", resolve));
  return {
    send,
    next: (type) => {
      const match = (event) => event.type === type || event.type === "fatal";
      const found = events.find(match);
      if (found) {
        events.splice(events.indexOf(found), 1);
        return Promise.resolve(found);
      }
      return new Promise((resolve) => waiters.push({ match, resolve }));
    },
    close: () => {
      child.stdin.end();
      return exited;
    },
  };
}

/** One thread's folder, opened on the stand-in agent or on Pi, one worker at a time. */
function thread(t, home, endpoint, threadID = randomUUID().toUpperCase()) {
  const sessionDir = join(home, "sessions", threadID);
  const configs = {
    codex: { provider: "codex", model: "gpt-test", thinkingLevel: "high" },
    claude: { provider: "claude", model: "claude-test" },
    pi: { provider: "local", model, contextWindow: 32_768, endpoint },
  };
  let worker;
  return {
    threadID, sessionDir,
    async open(side, overrides = {}) {
      await worker?.close();
      worker = startWorker(t, home, side === "pi" ? "worker.mjs" : "agent-worker.mjs");
      worker.send({
        type: "open", cwd: home, sessionDir, threadID, config: configs[side],
        toolPermission: side === "pi" ? "fullAccess" : "auto", runtime: { binaryPath: "", launchArgs: "" }, ...overrides,
      });
      const ready = await worker.next("ready");
      assert.equal(ready.type, "ready", ready.error);
      return ready.messages;
    },
    async send(text, fields = {}) {
      worker.send({ type: "prompt", turnID: randomUUID().toUpperCase(), text, ...fields });
      const finished = await worker.next("finished");
      assert.equal(finished.error, undefined);
      return finished.messages;
    },
    async fork(messageID) {
      const forkID = randomUUID().toUpperCase();
      mkdirSync(join(home, "sessions", forkID));
      worker.send({ type: "fork", threadID: forkID, messageID });
      assert.equal((await worker.next("forked")).error, undefined);
      return forkID;
    },
    async prepareRewind(messageID, fields = {}) {
      const requestID = randomUUID().toUpperCase();
      worker.send({ type: "prepareRewind", requestID, threadID, messageID, ...fields });
      const prepared = await worker.next("rewindPrepared");
      assert.equal(prepared.type, "rewindPrepared", prepared.error);
      assert.equal(prepared.requestID, fields.requestID ?? requestID);
      return { ...prepared, staged: join(sessionDir, ".rewind-" + prepared.requestID) };
    },
    async sentFile(messageID, attachmentID) {
      const requestID = randomUUID().toUpperCase();
      worker.send({ type: "readSentFile", requestID, messageID, attachmentID });
      const result = await worker.next("sentFile");
      assert.equal(result.requestID, requestID);
      return result.file;
    },
    async installRewind(staged) {
      await worker.close();
      worker = undefined;
      const historyFiles = readdirSync(sessionDir).filter((name) =>
        name === agentMessagesFile || name === agentThreadFile || name.endsWith(".jsonl"));
      for (const name of historyFiles) rmSync(join(sessionDir, name));
      for (const name of readdirSync(staged)) renameSync(join(staged, name), join(sessionDir, name));
      rmSync(staged, { recursive: true });
    },
    close: () => worker?.close(),
  };
}

const texts = (messages) => messages.map(({ role, text }) => [role, text.split(" | ").at(-1).split("User message:\n").at(-1)]);

test("a thread moves from an agent to Pi and back, and each side is handed what it has not seen", async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-switch-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  mkdirSync(join(home, "pi"));
  const { requests, endpoint } = await startModel(t);
  const chat = thread(t, home, endpoint);
  const savedThread = () => JSON.parse(readFileSync(join(chat.sessionDir, agentThreadFile), "utf8"));
  const savedRecords = () => readFileSync(join(chat.sessionDir, agentMessagesFile), "utf8").trim().split("\n").map(JSON.parse);

  await chat.open("codex");
  const onCodex = await chat.send("one");
  const seenByCodex = onCodex.at(-1).id;

  // Pi opens with the agent's part of the thread, which it cannot fork from, and its model has seen none of it.
  const moved = await chat.open("pi");
  assert.deepEqual(moved.map(({ id, role, canFork }) => [id, role, canFork]),
    onCodex.map(({ id, role }) => [id, role, false]));
  const first = await chat.send("two");
  const firstPrompt = requests.at(-1).at(-1)[1];
  assert.ok(firstPrompt.startsWith("Context handoff (full_thread_summary):\nProvider context handoff. " +
    `Thread: ${chat.threadID}. Covered app runs: 1-1.`), firstPrompt);
  assert.ok(firstPrompt.includes("; item=1; status=completed]\none\n\n"), firstPrompt);
  assert.ok(firstPrompt.endsWith("\n\nUser message:\ntwo"), firstPrompt);
  assert.deepEqual(texts(first), [["user", "one"], ["assistant", "one"], ["user", "two"], ["assistant", "pi: two"]]);
  assert.deepEqual(first.at(-2).handoffs, [{ provider: "local", model, fromModel: "gpt-test", fromProvider: "codex" }]);
  assert.equal(first.at(-1).canFork, true);
  // Once told, Pi's session holds the thread: the next message goes as it is, after the first one's handoff.
  const second = await chat.send("three");
  assert.deepEqual(requests.at(-1).map(([role, text]) => [role, text.split("User message:\n").at(-1)]),
    [["user", "two"], ["assistant", "pi: two"], ["user", "three"]]);
  assert.equal(second.at(-2).handoffs, undefined);

  // Back on the agent, its history has Pi's messages under the ids Pi gave them, and its session is owed them.
  const back = await chat.open("codex");
  assert.deepEqual(back.map(({ id }) => id), second.map(({ id }) => id));
  assert.deepEqual(back.at(-4).handoffs, [{ provider: "local", model, fromModel: "gpt-test", fromProvider: "codex" }]);
  assert.deepEqual(savedThread(), { version: 1, agent: "codex", session: "fake-session-1", catchUp: { after: seenByCodex } });
  assert.deepEqual(savedRecords().filter(({ source }) => source === "pi").map(({ role, kind, provider, model: ran }) =>
    [role ?? kind, provider, ran]), [
    ["user", "local", model], ["handoff", "local", model], ["assistant", "local", undefined],
    ["user", "local", model], ["assistant", "local", undefined],
  ]);
  const third = await chat.send("four");
  const backPrompt = third.at(-1).text;
  assert.ok(backPrompt.startsWith("gpt-test | auto | high | fake-session-1 | images=0 | tncode_threads | loopback | " +
    `Context handoff (delta_since_target_last_seen):\nProvider context handoff. Thread: ${chat.threadID}. ` +
    "Covered app runs: 2-3."), backPrompt);
  assert.ok(backPrompt.includes("\nSource item range: 3 through 6.\n"), backPrompt);
  assert.ok(backPrompt.includes("; item=6; status=completed]\npi: three\n\n"), backPrompt);
  assert.deepEqual(third.at(-2).handoffs, [{ provider: "codex", model: "gpt-test", fromModel: model, fromProvider: "local" }]);
  assert.equal(savedThread().catchUp, undefined);

  // Pi takes its session back and is handed only the agent's turn since. Opening twice takes it in once.
  await chat.open("pi");
  const again = await chat.open("pi");
  assert.deepEqual(again.map(({ id }) => id), third.map(({ id }) => id));
  const fourth = await chat.send("five");
  const lastPrompt = requests.at(-1).at(-1)[1];
  assert.ok(lastPrompt.startsWith("Context handoff (delta_since_target_last_seen):\nProvider context handoff. " +
    `Thread: ${chat.threadID}. Covered app runs: 4-4.`), lastPrompt);
  assert.ok(lastPrompt.includes("\nSource item range: 7 through 8.\n"), lastPrompt);
  assert.equal(requests.at(-1).length, 5, "Pi's own turns go to the model as its session keeps them");
  assert.deepEqual(fourth.at(-2).handoffs, [{ provider: "local", model, fromModel: "gpt-test", fromProvider: "codex" }]);
  assert.deepEqual(texts(fourth).map(([, text]) => text),
    ["one", "one", "two", "pi: two", "three", "pi: three", "four", "four", "five", "pi: five"]);

  // read_thread reads the whole thread whichever side ran last, and each side keeps the other's part once.
  await chat.close();
  assert.deepEqual(savedThreadMessages(chat.sessionDir, pi).map(({ text }) => text.split(" | ").at(-1).split("User message:\n").at(-1)),
    ["one", "one", "two", "pi: two", "three", "pi: three", "four", "four", "five", "pi: five"]);
  const sessionFile = readdirSync(chat.sessionDir).find((name) => name.endsWith(".jsonl"));
  const session = parseSessionEntries(readFileSync(join(chat.sessionDir, sessionFile), "utf8"));
  assert.deepEqual(session.filter(({ customType }) => customType === agentHistoryType).map(({ data }) =>
    data.records.filter(({ role }) => role).length), [2, 2]);
  await chat.open("claude");
  assert.equal(savedRecords().filter(({ role }) => role).length, 10);
  await chat.close();
});

test("a thread that started on Pi moves to an agent, and forks carry both parts", async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-switch-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  mkdirSync(join(home, "pi"));
  const { requests, endpoint } = await startModel(t);
  const chat = thread(t, home, endpoint);

  await chat.open("pi");
  const onPi = await chat.send("alpha");
  assert.equal(requests.at(-1).at(-1)[1], "alpha");

  // The agent starts with none of the thread, so its first message carries all of it.
  const moved = await chat.open("claude");
  assert.deepEqual(moved.map(({ id, canFork }) => [id, canFork]), [[onPi[0].id, false], [onPi[1].id, true]]);
  const first = await chat.send("beta");
  assert.ok(first.at(-1).text.includes(" | new | images=0 | tncode_threads | loopback | Context handoff (full_thread_summary):\n"),
    first.at(-1).text);
  assert.ok(first.at(-1).text.includes("; item=2; status=completed]\npi: alpha\n\n"));
  assert.deepEqual(first.at(-2).handoffs, [{ provider: "claude", model: "claude-test", fromModel: model, fromProvider: "local" }]);

  // A fork the agent makes ends at its reply and holds Pi's part too. It opens on Pi, which is handed all of it.
  const agentFork = thread(t, home, endpoint, await chat.fork(first.at(-1).id));
  assert.deepEqual(readdirSync(agentFork.sessionDir).sort(), [agentThreadFile, agentMessagesFile]);
  const forked = await agentFork.open("pi", { forkMessageID: first.at(-1).id });
  assert.deepEqual(forked.map(({ id }) => id), first.map(({ id }) => id));
  await agentFork.send("gamma");
  assert.ok(requests.at(-1).at(-1)[1].startsWith("Context handoff (full_thread_summary):\n"));
  assert.ok(requests.at(-1).at(-1)[1].includes("; item=1; status=completed]\nalpha\n\n"));
  await agentFork.close();

  // A fork Pi makes ends at its reply and holds the agent's part too. It opens on an agent with all of it.
  await chat.open("pi");
  const onPiAgain = await chat.send("delta");
  const piFork = thread(t, home, endpoint, await chat.fork(onPiAgain.at(-1).id));
  assert.deepEqual(readdirSync(piFork.sessionDir), [piFork.threadID + ".jsonl"]);
  const opened = await piFork.open("codex", { forkMessageID: onPiAgain.at(-1).id });
  assert.deepEqual(opened.map(({ id }) => id), onPiAgain.map(({ id }) => id));
  const told = await piFork.send("epsilon");
  assert.ok(told.at(-1).text.includes("Context handoff (full_thread_summary):\n"), told.at(-1).text);
  assert.ok(told.at(-1).text.includes("; item=6; status=completed]\npi: delta\n\n"), told.at(-1).text);
  await piFork.close();
  await chat.close();
});

test("a side chat keeps only its own turns visible when switching from Pi to an agent and back", async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-side-switch-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  mkdirSync(join(home, "pi"));
  const { requests, endpoint } = await startModel(t);
  const parent = thread(t, home, endpoint);
  await parent.open("pi");
  const parentMessages = await parent.send("parent-only context");
  await parent.close();

  const chat = thread(t, home, endpoint);
  const sideChatSource = { threadID: parent.threadID, sessionDir: parent.sessionDir, cutoff: parentMessages.at(-1).id };
  assert.deepEqual(await chat.open("pi", { sideChatSource }), []);
  const onPi = await chat.send("child on Pi");
  assert.deepEqual(texts(onPi), [["user", "child on Pi"], ["assistant", "pi: child on Pi"]]);
  assert.deepEqual(requests.at(-1), [
    ["user", "parent-only context"], ["assistant", "pi: parent-only context"], ["user", "child on Pi"],
  ]);

  const reopened = { sideChatSource, requireHistory: true };
  await assert.rejects(chat.open("codex", { ...reopened, sideChatSource: { ...sideChatSource, cutoff: "missing" } }),
    /The side chat’s starting history is incomplete/);
  assert.deepEqual(await chat.open("codex", reopened), onPi);
  const onAgent = await chat.send("child on Codex");
  assert.deepEqual(texts(onAgent), [...texts(onPi), ["user", "child on Codex"], ["assistant", "child on Codex"]]);
  assert.match(onAgent.at(-1).text, /Context handoff \(full_thread_summary\)/);
  assert.match(onAgent.at(-1).text, /pi: child on Pi/);

  assert.deepEqual((await chat.open("pi", reopened)).map(({ id }) => id), onAgent.map(({ id }) => id));
  const backOnPi = await chat.send("child back on Pi");
  assert.deepEqual(texts(backOnPi), [...texts(onAgent), ["user", "child back on Pi"], ["assistant", "pi: child back on Pi"]]);
  const prompt = requests.at(-1).at(-1)[1];
  assert.match(prompt, /Context handoff \(delta_since_target_last_seen\)/);
  assert.match(prompt, /child on Codex/);
  await chat.close();
});


test("native rewind keeps the retained receipts and starts fresh, including a pending native fork", { timeout: 20_000 }, async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-rewind-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  mkdirSync(join(home, "pi"));
  const { endpoint } = await startModel(t);
  const chat = thread(t, home, endpoint);
  const originalConfig = { config: { provider: "codex", model: "gpt-forks" } };
  await chat.open("codex", originalConfig);
  const file = { mimeType: "text/plain", data: Buffer.from("example").toString("base64") };
  const attachment = { id: randomUUID().toUpperCase(), name: "example.txt", payload: file };
  const submissionID = randomUUID().toUpperCase();
  const kept = await chat.send("keep-native", { submissionID, attachments: [attachment] });
  const childID = await chat.fork(kept[1].id);
  await chat.open("pi");
  const onPi = await chat.send("discard-pi", { attachments: [attachment] });
  await chat.open("codex", originalConfig);
  const last = await chat.send("discard-native");
  const target = onPi[2].id;
  assert.deepEqual(await chat.sentFile(target, attachment.id), file);
  const live = readdirSync(chat.sessionDir).map((name) => [name, readFileSync(join(chat.sessionDir, name), "utf8")]);
  assert.ok(live.some(([name]) => name.endsWith(".jsonl")));
  assert.match((await chat.prepareRewind(target, { threadID: randomUUID() })).error, /no longer open/);
  assert.match((await chat.prepareRewind(last.at(-1).id)).error, /start of a turn/);
  const { requestID, staged, error } = await chat.prepareRewind(target);
  assert.equal(error, undefined);
  assert.deepEqual(readdirSync(staged).sort(), [agentThreadFile, agentMessagesFile]);
  for (const [name, data] of live) assert.equal(readFileSync(join(chat.sessionDir, name), "utf8"), data);
  const recordLines = readFileSync(join(staged, agentMessagesFile), "utf8");
  assert.match((await chat.prepareRewind(target, { requestID })).error, /Could not prepare/);
  assert.equal(readFileSync(join(staged, agentMessagesFile), "utf8"), recordLines);
  assert.deepEqual(recordLines.trim().split("\n").map(JSON.parse).map(({ id, session, cursor }) => [id, session, cursor]),
    [[kept[0].id, undefined, undefined], [kept[1].id, "fake-session-1", "mark-1"]]);

  await chat.installRewind(staged);
  const child = thread(t, home, endpoint, childID);
  assert.deepEqual((await child.open("codex", { ...originalConfig, forkMessageID: kept[1].id })).map(({ id }) => id),
    kept.map(({ id }) => id));
  const forked = await child.send("which-session");
  assert.equal(forked.at(-1).text,
    'fork of {"session":"fake-session-1","cursor":"mark-1","latest":false}');
  await child.close();

  const reopened = await chat.open("claude");
  assert.deepEqual(reopened, kept);
  assert.equal(reopened[0].submissionID, submissionID);
  assert.deepEqual(await chat.sentFile(kept[0].id, attachment.id), file);
  const continued = await chat.send("edited-native");
  assert.match(continued.at(-1).text, / \| new \| .*Context handoff \(full_thread_summary\)/);
  assert.match(continued.at(-1).text, /keep-native/);
  assert.doesNotMatch(continued.at(-1).text, /discard-pi|discard-native/);
  await chat.open("codex", originalConfig);
  const again = await chat.send("back to Codex");
  assert.match(again.at(-1).text, / \| new \| .*Context handoff \(full_thread_summary\)/);
  assert.doesNotMatch(again.at(-1).text, /discard-pi|discard-native/);
  await chat.close();
});

test("Pi rewind preserves its session ID, foreign turns and the earlier roots before a fresh context", { timeout: 20_000 }, async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-rewind-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  mkdirSync(join(home, "pi"));
  const { endpoint, requests } = await startModel(t);
  const chat = thread(t, home, endpoint);
  await chat.open("claude");
  await chat.send("widget");
  const widgets = join(chat.sessionDir, "visualizations");
  const widgetFiles = readdirSync(widgets);
  assert.equal(widgetFiles.length, 1);

  await chat.open("pi");
  await chat.send("keep-old-root");
  const submissionID = randomUUID().toUpperCase();
  const kept = await chat.send("keep-fresh-root", { freshContext: true, submissionID });
  const removed = await chat.send("discard-pi-tail");
  await chat.open("claude");
  await chat.send("discard-native-tail");
  await chat.open("pi");
  const originalFile = readdirSync(chat.sessionDir).find((name) => name.endsWith(".jsonl"));
  const original = readFileSync(join(chat.sessionDir, originalFile), "utf8");
  const { staged, error } = await chat.prepareRewind(removed.at(-2).id);
  assert.equal(error, undefined);
  assert.deepEqual(readdirSync(staged), [chat.threadID + ".jsonl"]);
  assert.equal(readFileSync(join(chat.sessionDir, originalFile), "utf8"), original);
  const prefix = readFileSync(join(staged, chat.threadID + ".jsonl"), "utf8");
  assert.equal(parseSessionEntries(prefix)[0].id, chat.threadID);
  assert.doesNotMatch(prefix, /discard-pi-tail|discard-native-tail/);
  await chat.installRewind(staged);
  assert.deepEqual(readdirSync(widgets), widgetFiles);
  const reopened = await chat.open("pi");
  assert.deepEqual(reopened, kept);
  assert.equal(reopened.at(-2).submissionID, submissionID);
  const continued = await chat.send("edited-pi");
  assert.deepEqual(requests.at(-1), [["user", "keep-fresh-root"], ["assistant", "pi: keep-fresh-root"], ["user", "edited-pi"]]);
  assert.deepEqual(continued.slice(0, kept.length), kept);

  const imported = await chat.open("claude");
  assert.equal(imported.find(({ id }) => id === kept.at(-2).id).submissionID, submissionID);
  const onAgent = await chat.send("next-agent");
  assert.match(onAgent.at(-1).text, / \| new \| .*Context handoff \(full_thread_summary\)/);
  assert.match(onAgent.at(-1).text, /keep-fresh-root/);
  assert.doesNotMatch(onAgent.at(-1).text, /keep-old-root|discard-pi-tail|discard-native-tail/);
  await chat.close();
});

test("rewinding the first visible prompt stages an empty conversation on the same thread", { timeout: 20_000 }, async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-rewind-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  mkdirSync(join(home, "pi"));
  const { requests, endpoint } = await startModel(t);
  const chat = thread(t, home, endpoint);
  await chat.open("codex");
  const first = await chat.send("discard-first");
  // Pi sees this as a held agent turn, even before Pi has ever persisted a session file of its own.
  await chat.open("pi");
  const { staged, error } = await chat.prepareRewind(first[0].id);
  assert.equal(error, undefined);
  assert.deepEqual(readdirSync(staged), []);
  await chat.installRewind(staged);
  assert.deepEqual(await chat.open("pi"), []);
  const sent = await chat.send("edited-first");
  assert.deepEqual(texts(sent), [["user", "edited-first"], ["assistant", "pi: edited-first"]]);
  assert.deepEqual(requests.at(-1), [["user", "edited-first"]]);
  await chat.close();
});


test("native rewind copies only the exact cursor and falls back to retained context when refused", { timeout: 15_000 }, async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-rewind-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  for (const model of ["gpt-forks", "gpt-forks-refused"]) {
    const chat = thread(t, home);
    const route = { config: { provider: "codex", model } };
    await chat.open("codex", route);
    const kept = await chat.send("retained-context");
    const sent = await chat.send("discarded-context");
    const { staged, error } = await chat.prepareRewind(sent.at(-2).id);
    assert.equal(error, undefined);
    await chat.installRewind(staged);
    assert.deepEqual(await chat.open("codex", route), kept);
    if (model === "gpt-forks") {
      const copied = await chat.send("which-session");
      assert.equal(copied.at(-1).text,
        'fork of {"session":"fake-session-1","cursor":"mark-1","latest":false}');
      assert.equal(copied.at(-2).handoffs, undefined);
    } else {
      const fallback = await chat.send("edited-context");
      assert.match(fallback.at(-1).text, / \| new \| .*Context handoff \(full_thread_summary\)/);
      assert.match(fallback.at(-1).text, /retained-context/);
      assert.doesNotMatch(fallback.at(-1).text, /discarded-context/);
    }
    await chat.close();
  }
});

import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync } from "node:fs";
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

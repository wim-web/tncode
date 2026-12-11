import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import {
  agentHistory, agentMessagesFile, agentThreadFile, forkBoundary, forkPoint, openAgentTranscript, readAgentThread, writeFork,
} from "./agent-transcript.mjs";

const user = (id, extra = {}) => ({ id, at: 1, role: "user", text: `ask ${id}`, model: "gpt-test", ...extra });
const reply = (id, extra = {}) => ({ id, at: 2, role: "assistant", text: `answer ${id}`, ...extra });

function sessions(t) {
  const root = mkdtempSync(join(tmpdir(), "tncode-transcript-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  return {
    folder: (threadID) => join(root, threadID),
    save(threadID, records) {
      mkdirSync(join(root, threadID), { recursive: true });
      writeFileSync(join(root, threadID, agentMessagesFile), records.map((record) => JSON.stringify(record) + "\n").join(""));
    },
  };
}

test("only a turn's whole reply offers a fork", () => {
  const records = [
    user("u1"), reply("p1", { isProgress: true }), reply("r1"), user("u2"), reply("r2", { incompleteReply: "interrupted" }),
    user("u3"), reply("r3", { text: " \n" }),
  ];
  assert.deepEqual(agentHistory(records).map(({ id, canFork }) => [id, canFork]),
    [["u1", false], ["p1", false], ["r1", true], ["u2", false], ["r2", false], ["u3", false], ["r3", false]]);
  const thread = randomUUID();
  for (const id of ["u1", "p1", "r2", "r3", "missing"]) {
    assert.equal(forkPoint({ records, messageID: id, thread, session: "s1" }), undefined);
  }
});

test("a turn's widgets show above its reply, after what the turn said along the way", () => {
  const first = "0f8fad5b-d9cb-469f-a165-70867728950e";
  const second = "7C9E6679-7425-40DE-944B-E07FC1F90AE7";
  const widget = (id, turn, title) => ({ kind: "visualization", id, turn, widget: id === "w1" ? first : second, title });
  const records = [
    user("u1"), reply("p1", { isProgress: true }), widget("w1", "u1", "launch_states"),
    reply("p2", { isProgress: true }), widget("w2", "u1", "error_state"), reply("r1"),
    user("u2"), widget("w3", "u2", "pending"),
    { kind: "visualization", id: "bad", turn: "u2", widget: "../x", title: "bad" },
  ];
  assert.deepEqual(agentHistory(records).map(({ id, text, widget: shown, canFork }) => [id, text, shown, canFork]), [
    ["u1", "ask u1", undefined, false],
    ["p1", "answer p1", undefined, false],
    ["p2", "answer p2", undefined, false],
    ["w1", "launch_states", { id: first.toUpperCase(), title: "launch_states" }, false],
    ["w2", "error_state", { id: second, title: "error_state" }, false],
    ["r1", "answer r1", undefined, true],
    ["u2", "ask u2", undefined, false],
    // A turn still running shows its widgets last, where its reply will come.
    ["w3", "pending", { id: second, title: "pending" }, false],
  ]);
});

test("a fork copies the HTML of the widgets in the history it copies", (t) => {
  const { folder, save } = sessions(t);
  const source = randomUUID();
  const fork = randomUUID();
  const kept = "0F8FAD5B-D9CB-469F-A165-70867728950E";
  const later = "7C9E6679-7425-40DE-944B-E07FC1F90AE7";
  const records = [
    user("u1"), { kind: "visualization", id: "w1", turn: "u1", widget: kept, title: "kept" }, reply("r1"),
    user("u2"), { kind: "visualization", id: "w2", turn: "u2", widget: later, title: "later" }, reply("r2"),
  ];
  save(source, records);
  mkdirSync(join(folder(source), "visualizations"));
  writeFileSync(join(folder(source), "visualizations", kept + ".html"), "<p>kept</p>");
  writeFileSync(join(folder(source), "visualizations", later + ".html"), "<p>later</p>");
  mkdirSync(folder(fork));
  writeFork({ records, point: { thread: source, message: "r1" }, thread: source, source: folder(source),
    destination: folder(fork), agent: "codex" });
  assert.equal(readFileSync(join(folder(fork), "visualizations", kept + ".html"), "utf8"), "<p>kept</p>");
  assert.throws(() => readFileSync(join(folder(fork), "visualizations", later + ".html")));
});

test("a fork's reply names the thread that ran its turn and the agent's session that holds it", () => {
  const thread = randomUUID();
  const other = randomUUID();
  const records = [user("u1"), reply("r1", { session: "s1", cursor: "c1" }), user("u2"), reply("r2", { session: "s2", cursor: "c2" })];
  assert.deepEqual(forkPoint({ records, messageID: "r1", thread, session: "s2" }), { thread, message: "r1", session: "s1" });
  // The session is the reply's own, also when the thread's session no longer holds its conversation.
  assert.deepEqual(forkPoint({ records, messageID: "r2", thread, session: "s3", holdsHistory: false }),
    { thread, message: "r2", session: "s2" });
  // A message another thread's turn made is held by that thread's session.
  const inherited = [user("u1", { thread: other }), reply("r1", { thread: other, session: "s1", cursor: "c1" }), user("u2"), reply("r2", { session: "s9" })];
  assert.deepEqual(forkPoint({ records: inherited, messageID: "r1", thread, session: "s9" }),
    { thread: other, message: "r1", session: "s1" });
  assert.deepEqual(forkPoint({ records: inherited, messageID: "r2", thread, session: "s9" }),
    { thread, message: "r2", session: "s9" });
});

test("a reply saved without its session takes the thread's only while it is the thread's latest message", () => {
  const thread = randomUUID();
  const other = randomUUID();
  const records = [user("u1"), reply("r1"), user("u2"), reply("r2")];
  assert.deepEqual(forkPoint({ records, messageID: "r2", thread, session: "s1" }), { thread, message: "r2", session: "s1" });
  assert.deepEqual(forkPoint({ records, messageID: "r1", thread, session: "s1" }), { thread, message: "r1" });
  assert.deepEqual(forkPoint({ records, messageID: "r2", thread, session: "s1", holdsHistory: false }), { thread, message: "r2" });
  assert.deepEqual(forkPoint({ records, messageID: "r2", thread, session: undefined }), { thread, message: "r2" });
  // A running turn goes on in the thread's session past it, also before the turn records its message. A reply that
  // names its session keeps it.
  assert.deepEqual(forkPoint({ records, messageID: "r2", thread, session: "s1", running: true }), { thread, message: "r2" });
  const named = [...records.slice(0, 3), reply("r2", { session: "s1", cursor: "c2" })];
  assert.deepEqual(forkPoint({ records: named, messageID: "r2", thread, session: "s1", running: true }),
    { thread, message: "r2", session: "s1" });
  // A fork that has not taken a turn yet has no session of its own: a fork from its last reply shares what it waits
  // for, and one from an earlier reply has no session to copy.
  const pending = { thread: other, message: "r2", session: "s1" };
  const copied = records.map((record) => ({ ...record, thread: other }));
  assert.deepEqual(forkPoint({ records: copied, messageID: "r2", thread, session: "new", pending }), pending);
  assert.notEqual(forkPoint({ records: copied, messageID: "r2", thread, session: "new", pending }), pending);
  assert.deepEqual(forkPoint({ records: copied, messageID: "r1", thread, session: "new", pending }), { thread: other, message: "r1" });
});

test("a fork's folder gets the history through its reply and the point it waits for", (t) => {
  const { folder } = sessions(t);
  const thread = randomUUID();
  const other = randomUUID();
  const records = [
    user("u1", { thread: other, queuedID: "q", submissionID: "s" }), reply("r1", { thread: other, session: "s1", cursor: "c1" }),
    user("u2", { queuedID: "q2" }), { id: "h", at: 3, kind: "handoff", turn: "u2", provider: "codex", model: "gpt-test" },
    reply("r2", { session: "s2", cursor: "c2" }), user("u3"), reply("r3", { session: "s2", cursor: "c3" }),
  ];
  const point = { thread, message: "r2", session: "s2" };
  const destination = folder(randomUUID());
  mkdirSync(destination, { recursive: true });
  writeFork({ records, point, thread, destination, agent: "codex" });
  assert.deepEqual(readAgentThread(destination), { agent: "codex", session: undefined, fork: point });
  assert.deepEqual(readFileSync(join(destination, agentMessagesFile), "utf8").trim().split("\n").map((line) => JSON.parse(line)), [
    user("u1", { thread: other }), reply("r1", { thread: other, session: "s1", cursor: "c1" }),
    user("u2", { thread }), records[3], reply("r2", { thread, session: "s2", cursor: "c2" }),
  ]);
  // A folder that holds a thread keeps it, and a point outside the history writes nothing.
  assert.throws(() => writeFork({ records, point, thread, destination, agent: "codex" }), { code: "EEXIST" });
  const empty = folder(randomUUID());
  mkdirSync(empty, { recursive: true });
  assert.throws(() => writeFork({ records, point: { ...point, message: "missing" }, thread, destination: empty, agent: "codex" }),
    { message: "The fork's reply is missing." });
  assert.equal(readAgentThread(empty), undefined);
});

test("a thread file names its fork only with a thread and a reply", (t) => {
  const { folder, save } = sessions(t);
  const thread = randomUUID();
  const read = (fork) => {
    const id = randomUUID();
    save(id, []);
    writeFileSync(join(folder(id), agentThreadFile), JSON.stringify({ version: 1, agent: "claude", session: null, fork }));
    return readAgentThread(folder(id));
  };
  assert.deepEqual(read({ thread, message: "r1", session: "s1", extra: 1 }),
    { agent: "claude", session: undefined, fork: { thread, message: "r1", session: "s1" } });
  assert.deepEqual(read({ thread, message: "r1", session: "" }).fork, { thread, message: "r1" });
  for (const fork of [undefined, null, "r1", { thread: "../elsewhere", message: "r1" }, { thread, message: "" }, { thread }]) {
    assert.deepEqual(read(fork), { agent: "claude", session: undefined });
  }
});

test("the agent cuts its session where the source's history now puts the fork's reply", (t) => {
  const { folder, save } = sessions(t);
  const source = randomUUID();
  const child = folder(randomUUID());
  const fork = { thread: source, message: "r1", session: "s1" };
  const head = [user("u1"), reply("r1", { session: "s1", cursor: "c1" })];
  const copied = head.map((record) => ({ ...record, thread: source }));
  const boundary = (later, point = fork, records = copied) => {
    save(source, [...head, ...later]);
    return forkBoundary(child, point, records);
  };

  // No session of the agent holds the reply.
  assert.equal(boundary([], { thread: source, message: "r1" }), undefined);
  assert.equal(boundary([], null), undefined);
  // The reply's turn is still the session's last.
  assert.deepEqual(boundary([]), { session: "s1", cursor: "c1", latest: true });
  // The source went on: the turn after the reply is where the session is cut.
  const second = [user("u2"), { id: "steer", at: 3, role: "user", text: "also" }, reply("p2", { isProgress: true }),
    reply("r2", { session: "s1", cursor: "c2" })];
  assert.deepEqual(boundary(second), { session: "s1", cursor: "c1", latest: false, next: "c2" });
  assert.deepEqual(boundary([...second, user("u3"), reply("r3", { session: "s1", cursor: "c3" })]),
    { session: "s1", cursor: "c1", latest: false, next: "c2" });
  // A turn that left no reply sits between the two, so the next reply's turn is not the one after the fork's.
  assert.deepEqual(boundary([user("u2"), user("u3"), reply("r3", { session: "s1", cursor: "c3" })]),
    { session: "s1", cursor: "c1", latest: false });
  assert.deepEqual(boundary([user("u2")]), { session: "s1", cursor: "c1", latest: false });
  assert.deepEqual(boundary([user("u2"), reply("r2", { session: "s1" })]), { session: "s1", cursor: "c1", latest: false });

  // Turns in another session of the agent left this one as it was: a fresh context, a history handed over, and a
  // session the agent replaced.
  assert.deepEqual(boundary([user("u2", { freshContext: true }), reply("r2", { session: "s2", cursor: "c2" })]),
    { session: "s1", cursor: "c1", latest: true });
  assert.deepEqual(boundary([user("u2"), { id: "h", at: 3, kind: "handoff", turn: "u2", provider: "codex", model: "gpt-test" },
    reply("r2", { session: "s2", cursor: "c2" })]), { session: "s1", cursor: "c1", latest: true });
  assert.deepEqual(boundary([user("u2"), reply("r2", { session: "s2", cursor: "c2" })]), { session: "s1", cursor: "c1", latest: true });
  assert.deepEqual(boundary([...second, user("u3"), reply("r3", { session: "s2", cursor: "c3" })]),
    { session: "s1", cursor: "c1", latest: false, next: "c2" });

  // The mark is the reply's only for the session the fork copies.
  const unmarked = [user("u1", { thread: source }), reply("r1", { thread: source })];
  assert.deepEqual(boundary([], fork, unmarked), { session: "s1", cursor: undefined, latest: true });
  assert.deepEqual(boundary([], { ...fork, session: "s0" }), { session: "s0", cursor: undefined, latest: true });

  // Without a source boundary, an existing native session may hold turns the source has rewound.
  rmSync(folder(source), { recursive: true });
  assert.deepEqual(forkBoundary(child, fork, copied), { session: "s1", cursor: "c1", latest: false });
  save(source, [user("u9"), reply("r9", { session: "s1", cursor: "c9" })]);
  assert.deepEqual(forkBoundary(child, fork, copied), { session: "s1", cursor: "c1", latest: false });
});

test("only the agent that ran a reply's turn copies its session for a fork", (t) => {
  const thread = randomUUID();
  const records = [
    user("u1"), reply("r1", { session: "old", cursor: "c1" }),
    user("u2", { provider: "claude" }), reply("r2", { provider: "claude", session: "c-1", cursor: "c2" }),
    user("u3", { provider: "codex" }), reply("r3", { provider: "codex", session: "x-1", cursor: "c3" }),
  ];
  // The thread runs on Codex now: Claude's session is not one it can copy, so that fork starts from the history.
  const point = (messageID, moved = true) =>
    forkPoint({ records, messageID, thread, session: "x-1", agent: "codex", moved });
  assert.deepEqual(point("r3"), { thread, message: "r3", session: "x-1" });
  assert.deepEqual(point("r2"), { thread, message: "r2" });
  // A reply saved before replies named their agent may be the other agent's once the thread has moved.
  assert.deepEqual(point("r1"), { thread, message: "r1" });
  assert.deepEqual(point("r1", false), { thread, message: "r1", session: "old" });

  // A fork that opens on another agent keeps its reply and drops the session only its source's agent could copy.
  const store = sessions(t);
  const fork = randomUUID();
  store.save(fork, records.slice(0, 4));
  writeFileSync(join(store.folder(fork), agentThreadFile),
    JSON.stringify({ version: 1, agent: "claude", session: null, fork: { thread, message: "r2", session: "c-1" } }) + "\n");
  const moved = openAgentTranscript(store.folder(fork), { agent: "codex" });
  assert.deepEqual(moved.fork, { thread, message: "r2" });
  assert.equal(moved.moved, true);
  assert.deepEqual(moved.catchUp, { after: undefined, from: "claude" });
  assert.deepEqual(readAgentThread(store.folder(fork)),
    { agent: "codex", session: undefined, others: { claude: { session: undefined, seen: "r2" } },
      fork: { thread, message: "r2" }, catchUp: { after: undefined, from: "claude" } });
});

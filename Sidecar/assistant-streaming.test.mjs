import assert from "node:assert/strict";
import { test } from "node:test";
import { createAssistantStreaming, responseStreamingMode } from "./assistant-streaming.mjs";
import { createWorkerOutput } from "./worker-output.mjs";

test("paragraph mode shows finished paragraphs at most every 400ms", () => {
  const streaming = createAssistantStreaming("paragraph");
  assert.equal(streaming.filter("Hello", 0), undefined);
  assert.equal(streaming.filter("Hello world.\n\nNext", 10), "Hello world.\n\n");
  // A paragraph that finishes within 400ms of the last delivery waits.
  assert.equal(streaming.filter("Hello world.\n\nNext one.\n\nThird", 200), undefined);
  assert.equal(streaming.filter("Hello world.\n\nNext one.\n\nThird.", 420), "Hello world.\n\nNext one.\n\n");
  assert.equal(streaming.delivered, "Hello world.\n\nNext one.\n\n");
});

test("paragraph mode shows a held reply whole once it has been idle for 800ms", () => {
  const streaming = createAssistantStreaming("paragraph");
  assert.equal(streaming.filter("Thinking about it", 0), undefined);
  assert.equal(streaming.nextIdleFlushAt(), 800);
  assert.equal(streaming.filter("Thinking about it more", 500), undefined);
  assert.equal(streaming.nextIdleFlushAt(), 1300);
  assert.equal(streaming.takeIdleFlush(1299), undefined);
  assert.equal(streaming.takeIdleFlush(1300), "Thinking about it more");
  assert.equal(streaming.nextIdleFlushAt(), null);
  assert.equal(streaming.delivered, "Thinking about it more");
});

test("paragraph boundaries follow Markdown blocks", () => {
  const at = (text) => createAssistantStreaming("paragraph").filter(text, 0);
  // A code block shows once its fence closes.
  assert.equal(at("Run:\n\n```sh\nnpm test\n"), "Run:\n\n");
  assert.equal(at("```sh\nnpm test\n```\nAfter"), "```sh\nnpm test\n```\n");
  // Each list item shows once the next one starts.
  assert.equal(at("Steps:\n- one\n- tw"), "Steps:\n- one\n");
  // A heading stays with the text under it.
  assert.equal(at("# Title\n\nBody"), undefined);
  assert.equal(at("Intro.\n\n## Title\nBody.\n\nMore"), "Intro.\n\n## Title\nBody.\n\n");
});

test("turn mode shows the reply only once it is complete", () => {
  const streaming = createAssistantStreaming("turn");
  assert.equal(streaming.filter("First.\n\nSecond", 0), undefined);
  assert.equal(streaming.filter("First.\n\nSecond.\n\nThird", 1000), undefined);
  assert.equal(streaming.nextIdleFlushAt(), null);
  assert.equal(streaming.complete(1001), "First.\n\nSecond.\n\nThird");
  assert.equal(streaming.complete(1002), undefined);
});

test("unknown modes fall back to paragraph, as T3 Code reads its old token mode", () => {
  assert.equal(responseStreamingMode("token"), "paragraph");
  assert.equal(responseStreamingMode(undefined), "paragraph");
  assert.equal(responseStreamingMode("turn"), "turn");
});

function output(t, options = {}) {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  let clock = 0;
  const events = [];
  const worker = createWorkerOutput((line) => events.push(JSON.parse(line)), { ...options, now: () => clock });
  return {
    worker,
    events,
    advance(ms) {
      clock += ms;
      t.mock.timers.tick(ms);
    },
  };
}

test("worker output holds partials back and shows them whole before a tool call", (t) => {
  const { worker, events, advance } = output(t);
  worker.emit({ type: "partial", text: "Let me look" });
  worker.emit({ type: "partial", text: "Let me look at the file." });
  assert.deepEqual(events, []);
  advance(100);
  worker.emit({ type: "activity", text: "read" });
  assert.deepEqual(events, [{ type: "partial", text: "Let me look at the file." }, { type: "activity", text: "read" }]);
});

test("worker output flushes an idle reply after 800ms", (t) => {
  const { worker, events, advance } = output(t);
  worker.emit({ type: "partial", text: "Still writing" });
  advance(799);
  assert.deepEqual(events, []);
  advance(1);
  assert.deepEqual(events, [{ type: "partial", text: "Still writing" }]);
});

test("worker output drops a held reply when its turn ends", (t) => {
  const { worker, events, advance } = output(t);
  worker.emit({ type: "partial", text: "Done" });
  worker.emit({ type: "finished", messages: [] });
  advance(1000);
  assert.deepEqual(events, [{ type: "finished", messages: [] }]);
});

test("an agent's history during the turn keeps the reply shown", (t) => {
  const { worker, events } = output(t, { keepsReplyAcrossHistory: true });
  worker.emit({ type: "partial", text: "One.\n\nTw" });
  worker.emit({ type: "history", messages: [] });
  assert.deepEqual(events, [
    { type: "partial", text: "One.\n\n" }, { type: "history", messages: [] }, { type: "partial", text: "One.\n\n" },
  ]);
});

test("Pi's history ends the streamed message", (t) => {
  const { worker, events, advance } = output(t);
  worker.emit({ type: "partial", text: "One.\n\nTw" });
  worker.emit({ type: "history", messages: [] });
  advance(1000);
  worker.emit({ type: "partial", text: "Next message.\n\nMore" });
  assert.deepEqual(events, [
    { type: "partial", text: "One.\n\n" }, { type: "history", messages: [] },
    { type: "partial", text: "Next message.\n\n" },
  ]);
});

test("the mode a prompt brings applies to its turn", (t) => {
  const { worker, events, advance } = output(t);
  worker.setResponseStreaming("turn");
  worker.emit({ type: "partial", text: "One.\n\nTwo.\n\nThree" });
  advance(2000);
  assert.deepEqual(events, []);
  worker.emit({ type: "agentQuestion", scope: {} });
  assert.deepEqual(events, [{ type: "partial", text: "One.\n\nTwo.\n\nThree" }, { type: "agentQuestion", scope: {} }]);
});

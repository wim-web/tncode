import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { test } from "node:test";
import { connectMcpTools } from "./mcp-bridge.mjs";
import { mcpServerName, startMcpServer } from "./mcp-server.mjs";
import { createPullRequestTools } from "./pull-request-tools.mjs";

test("Pi reaches the PR tools through the shared MCP server and gets a result only for its turn", async (t) => {
  const threadID = randomUUID();
  const turnID = randomUUID();
  let bridge;
  const requests = [];
  bridge = createPullRequestTools({
    enabled: true, threadID, currentTurn: () => turnID, redact: (x) => x.replaceAll("secret", "[removed]"),
    emit(event) {
      requests.push(event);
      bridge.respond({ ...event, turnID: randomUUID(), resultJSON: '{"wrong":true}' });
      bridge.respond({ ...event, requestID: event.requestID.toUpperCase(), resultJSON: '{"title":"secret"}' });
    },
  });
  const server = await startMcpServer({ tools: bridge.tools });
  t.after(() => server.close());
  const connection = await connectMcpTools({ server: mcpServerName, config: server.config });
  t.after(() => connection.close());
  const tool = connection.tools.find(({ name }) => name === "mcp__tncode__pull_request_read");
  const reply = await tool.execute("call", { number: 42 }, new AbortController().signal);
  assert.deepEqual(JSON.parse(reply.content[0].text), { title: "[removed]" });
  assert.equal(requests.length, 1);
  assert.equal(requests[0].threadID, threadID);
  assert.equal(requests[0].turnID, turnID);
  assert.equal(requests[0].name, "pull_request_read");
  assert.deepEqual(JSON.parse(requests[0].argumentsJSON), { number: 42 });
});

test("PR tools reject idle calls and cancel in-flight requests when the turn ends", async () => {
  const threadID = randomUUID();
  let turnID;
  const events = [];
  const bridge = createPullRequestTools({ enabled: true, threadID, currentTurn: () => turnID, emit: (event) => events.push(event), redact: String });
  const tool = bridge.tools.find(({ name }) => name === "pull_request_merge");
  const controller = new AbortController();
  assert.equal((await tool.call({}, { signal: controller.signal })).isError, true);
  assert.equal(events.length, 0);
  turnID = randomUUID();
  const call = tool.call({ number: 42 }, { signal: controller.signal });
  bridge.cancelAll();
  assert.equal((await call).isError, true);
  assert.deepEqual(events.map(({ type }) => type), ["pullRequestTool", "pullRequestToolCancelled"]);
  assert.equal(events[1].requestID, events[0].requestID);
});

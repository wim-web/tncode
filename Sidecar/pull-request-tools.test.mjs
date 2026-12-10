import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { test } from "node:test";
import { connectMcpTools } from "./mcp-bridge.mjs";
import { startMcpServer } from "./mcp-server.mjs";
import { createPullRequestTools } from "./pull-request-tools.mjs";

async function connectGroup(t, name, tools) {
  const server = await startMcpServer({ name, tools });
  t.after(() => server.close());
  const connection = await connectMcpTools({ server: name, config: server.config });
  t.after(() => connection.close());
  return connection.tools;
}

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
  const tools = await connectGroup(t, "tncode_pull_requests", bridge.pullRequestTools);
  const tool = tools.find(({ name }) => name === "mcp__tncode_pull_requests__pull_request_read");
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
  const tool = bridge.pullRequestTools.find(({ name }) => name === "pull_request_merge");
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


test("GitHub tools advertise batch caps and route expanded arguments through MCP", async (t) => {
  const threadID = randomUUID();
  const turnID = randomUUID();
  const requests = [];
  const bridge = createPullRequestTools({
    enabled: true, threadID, currentTurn: () => turnID, redact: String,
    emit(event) {
      requests.push(event);
      bridge.respond({ ...event, resultJSON: "{}" });
    },
  });
  const tools = [
    ...await connectGroup(t, "tncode_pull_requests", bridge.pullRequestTools),
    ...await connectGroup(t, "tncode_issues", bridge.issueTools),
    ...await connectGroup(t, "tncode_ci", bridge.ciTools),
  ];
  assert.equal(tools.length, 26);
  const execute = (name, args) => tools.find((tool) => tool.name.endsWith("__" + name))
    .execute("call", args, new AbortController().signal);
  const url = "https://github.com/fixture/workspace/pull/42";
  for (const [name, args] of [
    ["link_pull_requests", { urls: Array(101).fill(url) }],
    ["unlink_pull_requests", { states: [] }],
    ["write_pull_request_guides", { pullRequests: Array(21).fill({ url }) }],
    ["create_issue", { title: "x".repeat(1025) }],
    ["comment_on_issue", { key: "42", body: "" }],
  ]) {
    const reply = await execute(name, args);
    assert.equal(reply.isError, true);
  }
  assert.equal(requests.length, 0);
  for (const [name, args] of [
    ["list_issues", { cursors: { "fixture/workspace": "page-two" } }],
    ["set_issue_state", { key: "#42", state: "Completed" }],
    ["link_pull_requests", { urls: [url] }],
    ["unlink_pull_requests", { states: ["merged"] }],
    ["write_pull_request_guides", { pullRequests: [{ url }, { repository: "fixture/workspace", number: 43 }] }],
    ["read_pull_request_guide", { url }],
    ["pull_request_read", { number: 42, include: ["threads"], includeResolved: true }],
    ["pull_request_merge", { number: 42, expectedHeadSha: "a".repeat(40), auto: false, stack: true }],
  ]) {
    const reply = await execute(name, args);
    assert.deepEqual(JSON.parse(reply.content[0].text), {});
    assert.equal(requests.at(-1).name, name);
    assert.deepEqual(JSON.parse(requests.at(-1).argumentsJSON), args);
  }
});

test("Issue tools publish the eight names and route arguments and results for the active turn", async () => {
  const threadID = randomUUID();
  const turnID = randomUUID();
  const events = [];
  const bridge = createPullRequestTools({
    enabled: true, threadID, currentTurn: () => turnID, redact: String,
    emit(event) {
      events.push(event);
      bridge.respond({ ...event, resultJSON: '{"key":"42"}' });
    },
  });
  const cases = [
    ["list_issues", { cursors: { "fixture/workspace": "next" } }, true],
    ["read_issue", { key: "#42" }, true],
    ["create_issue", { title: "Title", labels: ["bug"], assignees: ["octocat"] }, false],
    ["comment_on_issue", { key: "42", body: "Comment" }, false],
    ["set_issue_state", { key: "42", state: "Completed" }, false],
    ["link_issue", { key: "42", threadId: threadID }, false],
    ["unlink_issue", { key: "42" }, false],
    ["list_thread_issues", {}, true],
  ];
  for (const [name, args, readOnly] of cases) {
    const tool = bridge.issueTools.find((candidate) => candidate.name === name);
    assert.equal(tool.annotations.readOnlyHint, readOnly);
    const result = await tool.call(args, { signal: new AbortController().signal });
    assert.deepEqual(JSON.parse(result.content[0].text), { key: "42" });
    assert.equal(events.at(-1).name, name);
    assert.deepEqual(JSON.parse(events.at(-1).argumentsJSON), args);
  }
});

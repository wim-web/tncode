import assert from "node:assert/strict";
import { test } from "node:test";
import {
  claudeSubagentResultText, createClaudeSubagents, createCodexSubagents, createCopilotSubagents, createSubagentRegistry,
} from "./provider-subagents.mjs";

function recorder() {
  const seen = { states: [], messages: [], activity: [] };
  return {
    seen,
    host: {
      subagent: (state) => seen.states.push(state),
      subagentMessage: (message) => seen.messages.push(message),
      subagentActivity: (activity) => seen.activity.push(activity),
    },
    last: (nativeId) => seen.states.filter((state) => state.nativeId === nativeId).at(-1),
  };
}

function clock() {
  let time = 1_000;
  return { now: () => time, advance: (ms) => { time += ms; } };
}

const agentCall = (id, input, parent = null) => ({
  type: "assistant", parent_tool_use_id: parent,
  message: { id: `msg-${id}`, content: [{ type: "tool_use", id, name: "Agent", input }] },
});
const started = (taskId, toolUseId, extra = {}) => ({
  type: "system", subtype: "task_started", task_id: taskId, tool_use_id: toolUseId, description: "Explore the repo",
  prompt: "Find every caller of open()", task_type: "local_agent", ...extra,
});

test("a settled subagent keeps its outcome and starts again only when the provider resumes it", () => {
  const { host, seen, last } = recorder();
  const time = clock();
  const registry = createSubagentRegistry(host, { now: time.now });
  assert.equal(registry.update("a", { status: "completed" }), undefined, "an unknown subagent starts only when it runs");
  registry.update("a", { status: "running", title: "Look", prompt: "Look around" });
  time.advance(5_000);
  registry.update("a", { status: "completed", result: "Found it" });
  registry.update("a", { status: "running" });
  registry.update("a", { status: "failed", result: "Found it again" });
  assert.deepEqual(last("a"), {
    nativeId: "a", status: "completed", title: "Look", prompt: "Look around", result: "Found it again",
    startedAt: 1_000, completedAt: 6_000, stoppable: false,
  });
  registry.update("a", { status: "running", reopen: true, prompt: "Look again" });
  assert.deepEqual(last("a"), {
    nativeId: "a", status: "running", title: "Look", prompt: "Look again", startedAt: 6_000, stoppable: false,
  });
  assert.deepEqual(seen.messages, [
    { nativeId: "a", id: "prompt:0", role: "user", text: "Look around" },
    { nativeId: "a", id: "prompt:1", role: "user", text: "Look again" },
  ]);
  assert.equal(registry.resultID("a"), "result:1");
});

test("Claude's result text drops the usage and agentId trailers and the hand-back frame, as in T3 Code", () => {
  const report = "## Findings\n\nopen() has two callers.";
  assert.equal(claudeSubagentResultText([{ type: "text", text: `${report}\n\nagentId: a1b2-c3 (use SendMessage with to: 'a1b2-c3' to continue this agent)\n<usage>total_tokens: 1200\ntool_uses: 3</usage>` }]).trim(), report);
  assert.equal(claudeSubagentResultText("[Subagent hand-back] The text below is the final report of a subagent you started. The report follows:\n  ## Findings\n  \n  open() has two callers."),
    "## Findings\n\nopen() has two callers.");
  assert.equal(claudeSubagentResultText("<tools-used-before-summary>Read, Grep</tools-used-before-summary>\nDone."), "Done.");
  assert.equal(claudeSubagentResultText({ content: [{ type: "text", text: "A" }, { type: "image" }, { type: "text", text: "B" }] }), "A\nB");
});

test("Claude's Agent tool, task events and subagent frames make one child per task, as ClaudeAdapterV2 reads them", () => {
  const { host, seen, last } = recorder();
  const time = clock();
  const subagents = createClaudeSubagents(host, {
    parentModel: "claude-opus-5-5", resolveModel: (model) => ({ sonnet: "claude-sonnet-5-5" })[model] ?? model,
    activityLabel: (name, input) => input?.command ?? name, now: time.now,
  });
  assert.equal(subagents.receive(agentCall("tool-1", { description: "Explore", prompt: "Find", model: "sonnet", effort: "low" })), false);
  subagents.receive(agentCall("tool-2", { description: "Review", prompt: "Review", model: "inherit" }));
  subagents.receive(started("task-1", "tool-1"));
  subagents.receive(started("task-2", "tool-2", { description: "Review the diff", prompt: "Review it" }));
  assert.deepEqual(last("task-1"), {
    nativeId: "task-1", status: "running", title: "Explore the repo", prompt: "Find every caller of open()",
    model: "claude-sonnet-5-5", effort: "low", startedAt: 1_000, stoppable: true,
  });
  assert.equal(last("task-2").model, "claude-opus-5-5", "inherit runs on the parent's model");

  // Shell and MCP background tasks and monitors are not subagents.
  for (const [index, type] of ["local_bash", "mcp_task", "monitor_mcp"].entries()) {
    subagents.receive(started(`bg-${index}`, undefined, { task_type: type }));
    subagents.receive({ type: "system", subtype: "task_progress", task_id: `bg-${index}`, description: "tail" });
    subagents.receive({ type: "system", subtype: "task_notification", task_id: `bg-${index}`, status: "completed", summary: "x" });
  }
  assert.equal(seen.states.some(({ nativeId }) => nativeId.startsWith("bg-")), false);

  subagents.receive({ type: "system", subtype: "task_progress", task_id: "task-1", tool_use_id: "tool-1",
    description: "Reading src/open.js\nand more", usage: { total_tokens: 1, tool_uses: 1, duration_ms: 1 } });
  assert.equal(last("task-1").progress, "Reading src/open.js");

  // The subagent's own frames go to its child thread; two text blocks of one message make one message.
  const frame = (content, id = "child-msg-1") => ({ type: "assistant", parent_tool_use_id: "tool-1", message: { id, content } });
  assert.equal(subagents.receive(frame([{ type: "text", text: "Looking at open()." }])), true);
  assert.equal(subagents.receive(frame([{ type: "text", text: "Two callers so far." }])), true);
  assert.equal(subagents.receive(frame([{ type: "tool_use", id: "t", name: "Bash", input: { command: "rg open(" } }], "child-msg-2")), true);
  assert.equal(subagents.receive({ type: "user", parent_tool_use_id: "tool-1", message: { content: [] } }), true);
  assert.deepEqual(seen.messages.filter(({ nativeId }) => nativeId === "task-1"), [
    { nativeId: "task-1", id: "prompt:0", role: "user", text: "Find every caller of open()" },
    { nativeId: "task-1", id: "message:child-msg-1", role: "assistant", text: "Looking at open()." },
    { nativeId: "task-1", id: "message:child-msg-1", role: "assistant", text: "Looking at open().\nTwo callers so far." },
  ]);
  assert.deepEqual(seen.activity, [{ nativeId: "task-1", text: "rg open(" }]);

  // A background agent's launch acknowledgement leaves it running; its tool result settles a foreground one.
  subagents.receive({ type: "user", parent_tool_use_id: null, tool_use_result: { status: "async_launched", agentId: "x" },
    message: { content: [{ type: "tool_result", tool_use_id: "tool-2", content: "Async agent launched successfully." }] } });
  assert.equal(last("task-2").status, "running");
  time.advance(2_000);
  subagents.receive({ type: "user", parent_tool_use_id: null,
    tool_use_result: { status: "completed", resolvedModel: "claude-sonnet-5-5", content: [] },
    message: { content: [{ type: "tool_result", tool_use_id: "tool-1",
      content: [{ type: "text", text: "Two callers.\nagentId: abc (use SendMessage with to: 'abc' to continue)\n<usage>total_tokens: 5</usage>" }] }] } });
  assert.deepEqual(last("task-1"), {
    nativeId: "task-1", status: "completed", title: "Explore the repo", prompt: "Find every caller of open()",
    model: "claude-sonnet-5-5", effort: "low", progress: "Reading src/open.js", result: "Two callers.",
    startedAt: 1_000, completedAt: 3_000, stoppable: false,
  });
  assert.deepEqual(seen.messages.at(-1), { nativeId: "task-1", id: "result:0", role: "assistant", text: "Two callers." });

  // The background one settles with its notification; a stopped one is cancelled.
  subagents.receive({ type: "system", subtype: "task_notification", task_id: "task-2", tool_use_id: "tool-2",
    status: "stopped", summary: "Stopped early", output_file: "" });
  assert.equal(last("task-2").status, "cancelled");
  assert.equal(last("task-2").result, "Stopped early");
  assert.equal(subagents.stoppable("task-2"), false);
  assert.deepEqual(subagents.working(), []);
});

test("a Claude subagent that already said its result does not repeat it, and a process that ends settles the rest", () => {
  const { host, seen, last } = recorder();
  const subagents = createClaudeSubagents(host, { parentModel: "claude-opus-5-5" });
  subagents.receive(agentCall("tool-1", { description: "A", prompt: "A" }));
  subagents.receive(started("task-1", "tool-1"));
  subagents.receive({ type: "assistant", parent_tool_use_id: "tool-1", message: { id: "m", content: [{ type: "text", text: "All done." }] } });
  subagents.receive({ type: "system", subtype: "task_notification", task_id: "task-1", status: "completed", summary: "All  done." });
  assert.equal(seen.messages.some(({ id }) => id.startsWith("result:")), false);
  assert.equal(last("task-1").model, undefined, "an Agent call without a model reports none");

  subagents.receive(agentCall("tool-2", { description: "B", prompt: "B" }));
  subagents.receive(started("task-2", "tool-2"));
  subagents.receive({ type: "system", subtype: "task_notification", task_id: "task-2", status: "failed", summary: "Crashed" });
  assert.equal(last("task-2").status, "failed");

  subagents.receive(agentCall("tool-3", { description: "C", prompt: "C" }));
  subagents.receive(started("task-3", "tool-3"));
  subagents.settleWorking("cancelled");
  assert.equal(last("task-3").status, "cancelled");
});

test("Codex's spawnAgent, subAgentActivity and collab states follow T3 Code's status map, and the child's thread is its own", () => {
  const { host, seen, last } = recorder();
  const time = clock();
  const subagents = createCodexSubagents(host, { activityLabel: (item) => item.command ?? item.tool, now: time.now });
  const parent = "thread-parent";
  const at = (threadId, extra = {}) => ({ threadId, turnId: `turn-${threadId}`, ...extra });
  // The child's turn can start before the spawn call completes.
  assert.equal(subagents.notification("turn/started", at("child-1", { turn: { id: "turn-child-1" } }), parent), true);
  assert.equal(subagents.notification("item/completed", at(parent, { item: {
    type: "collabAgentToolCall", id: "call-1", tool: "spawnAgent", status: "completed", senderThreadId: parent,
    receiverThreadIds: ["child-1", "child-2"], prompt: "Audit the tests", model: "gpt-5.5", reasoningEffort: "high",
    agentsStates: {},
  } }), parent), false);
  assert.deepEqual(last("child-1"), {
    nativeId: "child-1", status: "running", prompt: "Audit the tests", model: "gpt-5.5", effort: "high",
    startedAt: 1_000, stoppable: false,
  });
  assert.deepEqual(seen.messages.map(({ nativeId, id, role }) => [nativeId, id, role]),
    [["child-1", "prompt:0", "user"], ["child-2", "prompt:0", "user"]]);

  // The child's items: its commands are its progress, its messages its own, its final answer its result.
  subagents.notification("item/started", at("child-1", { item: { type: "commandExecution", id: "c", command: "npm test" } }), parent);
  assert.equal(last("child-1").progress, "npm test");
  assert.deepEqual(seen.activity, [{ nativeId: "child-1", text: "npm test" }]);
  subagents.notification("item/agentMessage/delta", at("child-1", { itemId: "m1", delta: "All " }), parent);
  subagents.notification("item/completed", at("child-1", { item: { type: "agentMessage", id: "m1", text: "All green.", phase: "final_answer" } }), parent);
  assert.deepEqual(seen.messages.at(-1), { nativeId: "child-1", id: "message:m1", role: "assistant", text: "All green." });
  assert.equal(seen.messages.filter(({ id }) => id === "message:m1").length, 1, "a message arrives whole");
  assert.equal(last("child-1").result, "All green.");
  time.advance(4_000);
  subagents.notification("turn/completed", at("child-1", { turn: { id: "turn-child-1", status: "completed" } }), parent);
  assert.equal(last("child-1").status, "completed");
  assert.equal(last("child-1").completedAt, 5_000);
  // A second turn of the child reopens it.
  time.advance(1_000);
  subagents.notification("turn/started", at("child-1", { turn: { id: "turn-2" } }), parent);
  assert.equal(last("child-1").status, "running");
  assert.equal(last("child-1").result, undefined);
  assert.equal(last("child-1").startedAt, 6_000);

  // The other collab tools report the agents' states; a state's message is the result.
  subagents.notification("item/started", at(parent, { item: { type: "subAgentActivity", id: "act", kind: "started",
    agentThreadId: "child-3", agentPath: "/root/explorer" } }), parent);
  assert.equal(last("child-3").title, "/root/explorer");
  assert.equal(seen.messages.some(({ nativeId }) => nativeId === "child-3"), false, "no prompt to seed");
  const states = { pendingInit: "pending", running: "running", interrupted: "interrupted", completed: "completed",
    errored: "failed", shutdown: "cancelled", notFound: "failed" };
  for (const [index, [state, status]] of Object.entries(states).entries()) {
    const threadId = `state-${index}`;
    subagents.notification("item/completed", at(parent, { item: { type: "collabAgentToolCall", id: `s${index}`,
      tool: "spawnAgent", receiverThreadIds: [threadId], agentsStates: {} } }), parent);
    subagents.notification("item/completed", at(parent, { item: { type: "collabAgentToolCall", id: `w${index}`,
      tool: "wait", receiverThreadIds: [threadId], agentsStates: { [threadId]: { status: state, message: `said ${state}` } } } }), parent);
    assert.equal(last(threadId).status, status, state);
  }
  // Without the child's own answer, a settled state's message stands in as its last message.
  assert.deepEqual(seen.messages.at(-1), { nativeId: "state-6", id: "result:0", role: "assistant", text: "said notFound" });
  subagents.notification("item/completed", at(parent, { item: { type: "subAgentActivity", id: "act-2", kind: "interrupted",
    agentThreadId: "child-3", agentPath: "/root/explorer" } }), parent);
  assert.equal(last("child-3").status, "interrupted");
  // Other threads stay with the parent's own handling.
  assert.equal(subagents.notification("item/completed", at("unknown", { item: { type: "agentMessage", id: "x", text: "?" } }), parent), false);
});

test("Copilot's task tool registers a subagent, its agent id routes its own words and tools, and subagent events settle it", () => {
  const { host, seen, last } = recorder();
  const subagents = createCopilotSubagents(host, { activityLabel: (tool) => tool.title });
  assert.equal(subagents.toolCall({ toolCallId: "read", rawInput: { path: "a" }, status: "pending" }), false);
  assert.equal(subagents.toolCall({ toolCallId: "task-1", status: "pending",
    rawInput: { agent_type: "explore", prompt: "Map the repo", description: "Explore", model: "gpt-5.5", mode: "background" } }), true);
  assert.equal(last("task-1").status, "running");
  assert.equal(last("task-1").title, "Explore");
  subagents.sessionEvent({ type: "subagent.started", agentId: "agent-1", data: { toolCallId: "task-1" } });
  assert.equal(subagents.taskOf("agent-1"), "task-1");
  subagents.childText("task-1", "Found ");
  subagents.childText("task-1", "two packages.");
  subagents.childToolCall("task-1", { title: "List files" });
  // A background task's call completing does not end it; its subagent event does.
  subagents.toolCall({ toolCallId: "task-1", status: "completed", rawInput: { agent_type: "explore", prompt: "Map the repo", mode: "background" } });
  assert.equal(last("task-1").status, "running");
  subagents.childText("task-1", "Done mapping.");
  subagents.sessionEvent({ type: "subagent.completed", agentId: "agent-1", data: { toolCallId: "task-1" } });
  assert.equal(last("task-1").status, "completed");
  assert.equal(subagents.taskOf("agent-1"), undefined);
  assert.deepEqual(seen.messages.map(({ role, text }) => [role, text]), [
    ["user", "Map the repo"], ["assistant", "Found two packages."], ["assistant", "Done mapping."],
  ]);
  assert.deepEqual(seen.activity, [{ nativeId: "task-1", text: "List files" }]);

  subagents.toolCall({ toolCallId: "task-2", status: "pending", rawInput: { agent_type: "fix", prompt: "Fix it" } });
  subagents.toolCall({ toolCallId: "task-2", status: "completed", rawInput: { agent_type: "fix", prompt: "Fix it" },
    rawOutput: { content: "Fixed the build." } });
  assert.equal(last("task-2").status, "completed");
  assert.deepEqual(seen.messages.at(-1), { nativeId: "task-2", id: "result:0", role: "assistant", text: "Fixed the build." });
  subagents.toolCall({ toolCallId: "task-3", status: "pending", rawInput: { agent_type: "x", prompt: "X" } });
  subagents.sessionEvent({ type: "subagent.failed", agentId: "agent-3", data: { toolCallId: "task-3", error: "Model unavailable" } });
  assert.equal(last("task-3").status, "failed");
  assert.equal(last("task-3").result, "Model unavailable");
});

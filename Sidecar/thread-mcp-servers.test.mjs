import assert from "node:assert/strict";
import { test } from "node:test";
import { connectMcpTools } from "./mcp-bridge.mjs";
import { createAutomationTools } from "./automation-tools.mjs";
import { visualizationInstructions } from "./chat-instructions.mjs";
import { createDelegationTools } from "./delegation-tools.mjs";
import { createPullRequestTools } from "./pull-request-tools.mjs";
import { createSecretRequests } from "./secret-requests.mjs";
import { startThreadMcpServers } from "./thread-mcp-servers.mjs";
import { createThreadReader } from "./thread-reader.mjs";
import { createVisualizeTools } from "./visualize-tools.mjs";

async function catalog(t, options) {
  const servers = await startThreadMcpServers({
    threadReader: createThreadReader({}),
    secrets: createSecretRequests({}),
    pullRequests: createPullRequestTools(options),
    delegation: createDelegationTools(options),
    automations: createAutomationTools(options),
    visualize: createVisualizeTools({}),
  });
  t.after(() => servers.forEach((server) => server.close()));
  const groups = new Map();
  for (const { config } of servers) {
    const client = await connectMcpTools({ server: config.name, config });
    t.after(() => client.close());
    assert.ok(client.instructions, config.name);
    groups.set(config.name, client);
  }
  return groups;
}

test("a thread advertises its tools once under purpose-specific MCP names with discovery instructions", async (t) => {
  const groups = await catalog(t, { enabled: true });
  const expected = {
    tncode_threads: [1, "read_thread"],
    tncode_secrets: [1, "request_secret"],
    tncode_pull_requests: [16, "pull_request_review"],
    tncode_issues: [8, "read_issue"],
    tncode_ci: [2, "ci_logs"],
    tncode_delegation: [4, "delegate_task"],
    tncode_automations: [3, "schedule_task"],
    tncode_visualize: [2, "show_widget"],
  };
  assert.deepEqual([...groups.keys()].sort(), Object.keys(expected).sort());
  const seen = new Set();
  for (const [name, { tools }] of groups) {
    const [count, example] = expected[name];
    assert.equal(tools.length, count, name);
    assert.ok(tools.some((tool) => tool.name === `mcp__${name}__${example}`));
    for (const tool of tools) {
      const bareName = tool.name.split("__").at(-1);
      assert.ok(!seen.has(bareName), bareName);
      seen.add(bareName);
    }
  }
  assert.equal(groups.get("tncode_visualize").instructions, visualizationInstructions);
});

test("disabled groups disappear while an event-only automation still describes its one tool", async (t) => {
  const base = ["tncode_secrets", "tncode_threads", "tncode_visualize"];
  const disabled = await catalog(t, { enabled: false });
  assert.deepEqual([...disabled.keys()].sort(), base);
  const onEvent = await catalog(t, { enabled: false, context: { url: "https://example.com" } });
  assert.deepEqual([...onEvent.keys()].sort(), ["tncode_automations", ...base]);
  const automation = onEvent.get("tncode_automations");
  assert.deepEqual(automation.tools.map((tool) => tool.name), ["mcp__tncode_automations__read_automation_event"]);
  assert.match(automation.instructions, /event that triggered/);
  assert.doesNotMatch(automation.instructions, /schedule/i);
});

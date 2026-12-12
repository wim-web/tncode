import { startMcpServer } from "./mcp-server.mjs";
import { visualizeServerName } from "./visualize-tools.mjs";

export async function startThreadMcpServers({ threadReader, secrets, pullRequests, delegation, automations, visualize }) {
  const groups = [
    ["tncode_threads", [threadReader.tool],
      "Read the conversation of a tncode thread attached by the user."],
    ["tncode_secrets", [secrets.tool],
      "Ask the user for a password, token or other secret through a private input card."],
    ["tncode_pull_requests", pullRequests.pullRequestTools,
      "Create, read, review, update, merge or watch GitHub pull requests. Manage thread links and PR review guides."],
    ["tncode_issues", pullRequests.issueTools,
      "Find, read, create, comment on or change the state of GitHub issues. Manage their links to tncode threads."],
    ["tncode_ci", pullRequests.ciTools,
      "Read GitHub Actions check logs and rerun failed jobs or a named check on a pull request."],
    ["tncode_delegation", delegation.tools,
      "Delegate work to a child agent now. Discover providers, models and machines, check progress or cancel the task."],
    ["tncode_automations", automations.tools, automations.instructions],
    [visualizeServerName, visualize.tools,
      "Use `show_widget` to display HTML previews, before-and-after comparisons, UI mockups, design previews, " +
      "diagrams, charts and interactive widgets inline. Avoid local HTML file links for previews."],
  ];
  const servers = [];
  try {
    for (const [name, tools, instructions] of groups) {
      if (tools.length) servers.push(await startMcpServer({ name, tools, instructions }));
    }
    return servers;
  } catch (error) {
    for (const server of servers) server.close();
    throw error;
  }
}

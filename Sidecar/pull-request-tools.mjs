import { randomUUID } from "node:crypto";
import { toolError, toolJSON } from "./mcp-server.mjs";

const string = { type: "string", minLength: 1, maxLength: 100_000 };
const body = { ...string, minLength: 0 };
const boolean = { type: "boolean" };
const positive = { type: "integer", minimum: 1, maximum: 2_147_483_647 };
const choice = (...values) => ({ type: "string", enum: values });
const names = { type: "array", items: string, minItems: 1, maxItems: 25 };
const target = { url: string, number: positive, repository: string, host: string };
const states = { type: "array", items: choice("open", "closed", "merged"), minItems: 1, maxItems: 3 };
const guideTarget = { type: "object", properties: target, additionalProperties: false };
const comment = {
  type: "object",
  properties: { path: string, line: positive, startLine: positive, side: choice("new", "old"), body: string },
  required: ["path", "line", "body"],
  additionalProperties: false,
};

const definitions = [
  ["pull_request_list", "List pull requests in this checkout's GitHub repository. Pass nextCursor as cursor to continue.",
    true, { state: choice("open", "closed", "merged", "all"), involvement: choice("all", "authored", "reviewing"),
      query: { ...string, maxLength: 200 }, cursor: string, page: positive, limit: { ...positive, maximum: 100 } }],
  ["pull_request_read", "Read a PR in this checkout's repository. Omit the target to read the current branch's PR. Includes headSha and, when requested, discussion and change details. Threads exclude resolved threads by default. Continue a section with its nextCursor.",
    true, { ...target, include: { type: "array", items: choice("body", "checks", "comments", "reviews", "threads", "files", "commits", "diff"), maxItems: 8 }, includeResolved: boolean, cursor: string }],
  ["pull_request_create", "Push this checkout's committed branch, open its PR and link it to this thread. Returns an existing open PR for the same branch.",
    false, { title: string, body, base: string, draft: boolean }, ["title", "body"]],
  ["pull_request_update", "Edit a PR's title, body, labels, reviewers, open or closed state, or draft status.",
    false, { ...target, title: string, body, ready: boolean, state: choice("open", "closed"), addLabels: names, removeLabels: names, requestReviewers: names }],
  ["pull_request_review", "Submit a PR review with optional inline comments. Approval requires the headSha from pull_request_read as expectedHeadSha.",
    false, { ...target, verdict: choice("approve", "request-changes", "comment"), body, expectedHeadSha: string,
      comments: { type: "array", items: comment, maxItems: 50 } }, ["verdict"]],
  ["pull_request_respond", "Post a PR comment, or reply to, resolve or reopen an inline review thread using its reviewThreadId from pull_request_read.",
    false, { ...target, reviewThreadId: string, body: string, resolved: boolean }],
  ["pull_request_merge", "Merge the specified PR at expectedHeadSha from pull_request_read. Set stack to merge this PR and the open GitHub stack layers below it. Auto-merge can merge later pushes once requirements pass.",
    false, { ...target, expectedHeadSha: string, method: choice("squash", "merge", "rebase"), auto: boolean, stack: boolean }, ["expectedHeadSha"]],
  ["ci_logs", "Read the tail of failing GitHub Actions job logs, or the log for a named check.",
    true, { ...target, check: string, tailLines: { ...positive, maximum: 2000 } }],
  ["ci_rerun", "Rerun failed GitHub Actions jobs on this PR's head, or rerun a named job.",
    false, { ...target, check: string }],
  ["link_pull_request", "Link a pull request in this checkout's repository to this thread.", false, target],
  ["link_pull_requests", "Link up to 100 PR URLs in this checkout's repository to this thread. Reports invalid URLs and already-linked PRs separately.",
    false, { urls: { type: "array", items: string, minItems: 1, maxItems: 100 } }, ["urls"]],
  ["unlink_pull_request", "Remove the PR link and cancel its watch for this thread.", false, target],
  ["unlink_pull_requests", "Unlink this thread's PRs by last known state and stop their watches. Links without a known state stay linked.",
    false, { states }, ["states"]],
  ["list_thread_pull_requests", "List this thread's linked PRs, their last known state, and watch status. Pass nextCursor to continue.",
    true, { states: { ...states, minItems: 0 }, cursor: string }],
  ["write_pull_request_guides", "Start or join review guide runs for up to 20 PRs in this checkout's repository. Requires Review Guides to be enabled.",
    false, { pullRequests: { type: "array", items: guideTarget, minItems: 1, maxItems: 20 } }, ["pullRequests"]],
  ["read_pull_request_guide", "Read the stored review guide and run state for a PR, including whether the guide is stale.",
    true, target],
  ["watch_pull_request", "Watch this PR for new comments, reviews, check results, conflicts, and closure or merge. Handle existing feedback first. End the turn after starting the watch. Use until=merged to keep watching after checks finish.",
    false, { ...target, until: choice("checks", "merged") }],
  ["unwatch_pull_request", "Stop watching this pull request in this thread and keep its link.", false, target],
];

export function createPullRequestTools({ enabled, threadID, currentTurn, emit, redact }) {
  const pending = new Map();

  function cancel(requestID) {
    const request = pending.get(requestID);
    if (!request) return;
    emit({ type: "pullRequestToolCancelled", requestID, threadID, turnID: request.turnID });
    request.finish(toolError("The pull request tool call was cancelled."));
  }

  return {
    tools: enabled ? definitions.map(([name, description, readOnly, properties, required = []]) => ({
      name,
      description,
      inputSchema: { type: "object", properties, required, additionalProperties: false },
      annotations: {
        readOnlyHint: readOnly,
        destructiveHint: ["pull_request_merge", "unlink_pull_request", "unlink_pull_requests"].includes(name),
        openWorldHint: !["link_pull_request", "link_pull_requests", "unlink_pull_request", "unlink_pull_requests",
          "list_thread_pull_requests", "watch_pull_request", "unwatch_pull_request"].includes(name),
      },
      call(args, { signal }) {
        const turnID = currentTurn();
        if (!turnID || signal.aborted) return toolError("The pull request tool requires an active turn.");
        const requestID = randomUUID();
        return new Promise((resolve) => {
          const abort = () => cancel(requestID);
          const finish = (result) => {
            pending.delete(requestID);
            signal.removeEventListener("abort", abort);
            resolve(result);
          };
          pending.set(requestID, { turnID, finish });
          signal.addEventListener("abort", abort, { once: true });
          emit({ type: "pullRequestTool", requestID, threadID, turnID, name, argumentsJSON: JSON.stringify(args) });
        });
      },
    })) : [],
    respond({ requestID, threadID: requestedThread, turnID, resultJSON, error }) {
      const request = pending.get(requestID?.toLowerCase());
      if (!request || requestedThread?.toLowerCase() !== threadID.toLowerCase() ||
          turnID?.toLowerCase() !== request.turnID.toLowerCase() || request.turnID !== currentTurn()) return;
      if (error) return request.finish(toolError(redact(error)));
      try {
        request.finish(toolJSON(JSON.parse(resultJSON, (_key, value) => typeof value === "string" ? redact(value) : value)));
      } catch {
        request.finish(toolError("The app returned an unreadable pull request result."));
      }
    },
    cancelAll() {
      for (const requestID of pending.keys()) cancel(requestID);
    },
  };
}

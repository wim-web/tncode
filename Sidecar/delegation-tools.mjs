import { randomUUID } from "node:crypto";
import { toolError, toolJSON } from "./mcp-server.mjs";

const string = { type: "string", minLength: 1 };
const choice = (...values) => ({ type: "string", enum: values });
const object = (properties, required = []) => ({ type: "object", properties, required, additionalProperties: false });
const optionValue = { anyOf: [string, { type: "boolean" }] };
const target = object({
  providerInstanceId: string,
  driverKind: string,
  model: string,
  options: { anyOf: [
    { type: "object", additionalProperties: optionValue },
    { type: "array", items: object({ id: string, value: optionValue }, ["id", "value"]) },
  ] },
  environmentId: string,
  projectId: string,
});

const tools = [
  ["orchestrator_capabilities", "List providers, models, task modes and configured machines. Use a linkedEnvironments entry’s environmentId to read that machine’s capabilities.",
    object({ environmentId: string, search: { ...string, maxLength: 200 } }), true],
  ["delegate_task", "Start a child agent with only task. Use shared for this checkout or worktree for a separate checkout from the parent commit. Discover providers and options with orchestrator_capabilities. Completion wakes this thread. Use wait only when this turn needs the result.",
    object({
      task: { ...string, maxLength: 100_000 },
      title: { ...string, maxLength: 120 },
      role: choice("implementation", "research", "review", "design", "test", "general"),
      isolation: choice("shared", "worktree"),
      mode: choice("async", "wait"),
      timeoutMs: { type: "number", minimum: 0, maximum: 45_000 },
      clientRequestId: { ...string, maxLength: 200 },
      runtimeMode: choice("inherit", "approval-required", "auto-accept-edits", "auto", "full-access"),
      interactionMode: choice("inherit", "default", "plan"),
      target: { anyOf: [target, string] },
    }, ["task"]), false],
  ["task_status", "Read a task this thread started. Reading a finished result marks it delivered. A running task wakes this thread when it ends.",
    object({ taskId: string }, ["taskId"]), true],
  ["task_cancel", "Stop a delegated task this thread started. Its checkout and transcript remain available.",
    object({ taskId: string, reason: { ...string, maxLength: 2_000 }, clientRequestId: string }, ["taskId"]), false],
];

export function createDelegationTools({ enabled, threadID, currentTurn, emit, redact }) {
  const pending = new Map();

  function cancel(requestID) {
    const request = pending.get(requestID);
    if (!request) return;
    emit({ type: "delegationToolCancelled", requestID, threadID, turnID: request.turnID });
    request.finish(toolError("The delegation tool call was cancelled."));
  }

  return {
    tools: enabled ? tools.map(([name, description, inputSchema, readOnly]) => ({
      name,
      description,
      inputSchema,
      annotations: { readOnlyHint: readOnly, destructiveHint: false },
      call(args, { signal }) {
        const turnID = currentTurn();
        if (!turnID || signal.aborted) return toolError("The delegation tool requires an active turn.");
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
          emit({ type: "delegationTool", requestID, threadID, turnID, name, argumentsJSON: JSON.stringify(args) });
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
        request.finish(toolError("The app returned an unreadable delegation result."));
      }
    },
    cancelAll() {
      for (const requestID of pending.keys()) cancel(requestID);
    },
  };
}

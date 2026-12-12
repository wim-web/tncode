// Subagents an agent starts on its own, as T3 Code's adapters project them (ClaudeAdapterV2, CodexAdapterV2 and the
// ACP registry's copilotAcp.ts): Claude Code's Agent tool, Codex's spawnAgent and GitHub Copilot's task tool. Each one
// becomes a child thread in tncode with its prompt, its own messages, its progress and its result; the parent's
// transcript keeps only its own reply.
//
// The adapters report to the host (agent-worker.mjs):
//   host.subagent({ nativeId, status, title?, prompt?, model?, effort?, progress?, result?, startedAt?, completedAt?,
//                   stoppable })      the subagent's whole state each time it changes; times are epoch milliseconds
//   host.subagentMessage({ nativeId, id, role, text })   a message of the subagent's conversation: its prompt (user)
//                                                  or its own words (assistant); a later one with the same id
//                                                  replaces it
//   host.subagentActivity({ nativeId, text })      what the subagent is doing now, such as the command it runs

export const subagentStatuses = ["pending", "running", "waiting", "idle", "completed", "failed", "cancelled", "interrupted"];
const working = new Set(["pending", "running", "waiting"]);
export const isWorkingSubagent = (status) => working.has(status);

const textLimit = 100_000;
const lineLimit = 280;
const record = (value) => value && typeof value === "object" && !Array.isArray(value) ? value : undefined;
const text = (value) => typeof value === "string" && value.trim() ? value : undefined;
const clip = (value, limit = textLimit) => value.length > limit ? value.slice(0, limit - 1) + "…" : value;
const oneLine = (value) => {
  const line = text(value)?.split("\n").map((part) => part.trim()).find(Boolean);
  return line && clip(line, lineLimit);
};

/**
 * The subagents of one thread, as T3 Code updates its subagent records: an unknown subagent starts only when it runs,
 * a settled one starts again only when the provider resumes it (`reopen`), and its first outcome stays while a later
 * report may still bring its result. `stoppable` says whether the provider stops one subagent alone.
 */
export function createSubagentRegistry(host = {}, { stoppable = false, now = Date.now } = {}) {
  const entries = new Map();
  // The text last sent for each message, so an unchanged one is not sent again.
  const sent = new Map();

  function report(entry) {
    host.subagent?.({
      nativeId: entry.nativeId, status: entry.status,
      ...Object.fromEntries(["title", "prompt", "model", "effort", "progress", "result", "startedAt", "completedAt"]
        .filter((key) => entry[key] !== undefined).map((key) => [key, entry[key]])),
      stoppable: stoppable && working.has(entry.status),
    });
  }

  function update(nativeId, patch = {}) {
    if (typeof nativeId !== "string" || !nativeId) return;
    const existing = entries.get(nativeId);
    const status = subagentStatuses.includes(patch.status) ? patch.status : existing?.status;
    if (!existing && !working.has(status)) return;
    const settled = existing && !working.has(existing.status);
    const reopening = settled && working.has(status) && patch.reopen === true;
    if (settled && working.has(status) && !reopening) return existing;
    const entry = existing ? { ...existing } : { nativeId, startedAt: now() };
    if (reopening) {
      delete entry.progress;
      delete entry.result;
      delete entry.completedAt;
      entry.startedAt = now();
      entry.resultRun = (entry.resultRun ?? 0) + 1;
    }
    // A settled subagent keeps its first outcome; a later report may still bring its result.
    entry.status = settled && !reopening ? existing.status : status;
    for (const key of ["title", "prompt", "model", "effort"]) {
      const value = text(patch[key]);
      if (value !== undefined) entry[key] = clip(value.trim(), key === "prompt" ? textLimit : lineLimit);
    }
    const progress = oneLine(patch.progress);
    if (progress !== undefined && working.has(entry.status)) entry.progress = progress;
    const result = text(patch.result);
    if (result !== undefined) entry.result = clip(result);
    if (!working.has(entry.status)) entry.completedAt ??= now();
    entries.set(nativeId, entry);
    if (JSON.stringify(entry) !== JSON.stringify(existing)) report(entry);
    // T3 Code seeds the child thread with the prompt, and a resumed subagent's new prompt follows its earlier work.
    if ((!existing || reopening) && entry.prompt) message(nativeId, `prompt:${entry.resultRun ?? 0}`, entry.prompt, "user");
    return entry;
  }

  function message(nativeId, id, value, role = "assistant") {
    const words = text(value);
    if (!entries.has(nativeId) || typeof id !== "string" || !id || !words) return;
    const key = `${nativeId}\n${id}`;
    if (sent.get(key) === words) return;
    sent.set(key, words);
    host.subagentMessage?.({ nativeId, id, role, text: clip(words) });
  }

  return {
    update,
    get: (nativeId) => entries.get(nativeId),
    working: () => [...entries.values()].filter(({ status }) => working.has(status)),
    /** One of the subagent's own messages; a message with the same id replaces the earlier one. */
    message,
    /** The id of the message that shows the subagent's result in its current run. */
    resultID: (nativeId) => `result:${entries.get(nativeId)?.resultRun ?? 0}`,
    activity(nativeId, value) {
      const label = oneLine(value);
      const entry = entries.get(nativeId);
      if (!entry || !working.has(entry.status) || !label) return;
      host.subagentActivity?.({ nativeId, text: label });
    },
    /** Ends every working subagent, as T3 Code does when the provider's process goes away. */
    settleWorking(status) {
      for (const entry of [...entries.values()]) {
        if (working.has(entry.status)) update(entry.nativeId, { status });
      }
    },
  };
}

// MARK: Claude Code

// T3 Code's CLAUDE_OPAQUE_BACKGROUND_TASK_KINDS: tasks that are background work, not subagents. A backgrounded MCP
// tool call and a monitor are background work too.
const claudeBackgroundTaskTypes = new Set(["local_bash", "mcp_task"]);
const claudeAgentTools = new Set(["Agent", "Task"]);
const claudeWorkflowTaskType = "local_workflow";

export function isClaudeBackgroundTask(message) {
  const type = message?.task_type;
  return typeof type === "string" && (claudeBackgroundTaskTypes.has(type) || /monitor/i.test(type));
}

const toolsUsedNote = /^\s*<tools-used-before-summary>[^<]*<\/tools-used-before-summary>\s*/;
const handBackFrame = /^\[Subagent hand-back\] The text below is the final report of a subagent [^\n]* The report follows:\n/;
const usageTrailer = /(?:^|\n)<usage>[^<]*<\/usage>\s*$/;
const agentIdTrailer = /(?:^|\n)agentId: ([\w-]+) \(use SendMessage with to: '\1'[^\n]*\)\s*$/;

/** A tool result's text: a string, or its text blocks. */
function toolResultText(content) {
  if (typeof content === "string") return content;
  const blocks = Array.isArray(content) ? content : Array.isArray(record(content)?.content) ? content.content : [];
  return blocks.filter((block) => block?.type === "text" && typeof block.text === "string").map(({ text }) => text)
    .join("\n");
}

/**
 * T3 Code's claudeSubagentResultText: the subagent's report without Claude Code's tools-used note, `<usage>` and
 * `agentId:` trailers or "[Subagent hand-back]" frame.
 */
export function claudeSubagentResultText(content) {
  const unwrapped = toolResultText(content).replace(toolsUsedNote, "").replace(usageTrailer, "").replace(agentIdTrailer, "");
  const report = unwrapped.replace(handBackFrame, "");
  return report === unwrapped ? report : report.replace(/^ {2}/gm, "");
}

/** A background agent's tool result only says it started (T3 Code's isClaudeSubagentAsyncLaunchAck). */
function isAsyncLaunchAck(block, structured) {
  for (const value of [structured, record(block?.content)]) {
    if (value?.isAsync === true || value?.status === "async_launched") return true;
  }
  return toolResultText(block?.content).replace(toolsUsedNote, "").startsWith("Async agent launched successfully.");
}

/**
 * Claude Code's subagents from its SDK messages, as ClaudeAdapterV2 reads them. `parentModel` stands in for an Agent
 * tool's `model: "inherit"`; `resolveModel` names a model alias by its id; `activityLabel` names a tool call.
 */
export function createClaudeSubagents(host, { parentModel, resolveModel = (model) => model, activityLabel, now } = {}) {
  const registry = createSubagentRegistry(host, { stoppable: true, now });
  // The Agent tool calls not started yet: their model, effort and the subagent that made them.
  const launches = new Map();
  const taskByToolUse = new Map();
  const ignoredTasks = new Set();
  // The text blocks of each subagent's current message, which Claude Code sends one block at a time.
  const replies = new Map();

  function rememberLaunch(block, ownerToolUse) {
    if (typeof block.id !== "string" || launches.has(block.id) || taskByToolUse.has(block.id)) return;
    const input = record(block.input) ?? {};
    const requested = text(input.model)?.trim();
    const owner = ownerToolUse ? registry.get(taskByToolUse.get(ownerToolUse)) : undefined;
    const model = requested === "inherit" ? (ownerToolUse ? owner?.model : parentModel)
      : requested ? resolveModel(requested) : undefined;
    launches.set(block.id, { model, effort: text(input.effort)?.trim(), ownerModel: owner?.model });
    if (launches.size > 64) launches.delete(launches.keys().next().value);
  }

  function started(message) {
    if (isClaudeBackgroundTask(message)) {
      ignoredTasks.add(message.task_id);
      return;
    }
    const toolUse = typeof message.tool_use_id === "string" ? message.tool_use_id : undefined;
    const launch = toolUse ? launches.get(toolUse) : undefined;
    if (toolUse) {
      launches.delete(toolUse);
      taskByToolUse.set(toolUse, message.task_id);
    }
    const workflow = message.task_type === claudeWorkflowTaskType;
    const title = workflow ? `Workflow · ${text(message.workflow_name) ?? text(message.description) ?? "Untitled"}`
      : message.description;
    const before = registry.get(message.task_id)?.status;
    registry.update(message.task_id, {
      status: "running", reopen: true, title, prompt: message.prompt,
      model: launch?.model ?? launch?.ownerModel, effort: launch?.effort,
    });
    if (before && !working.has(before)) replies.delete(message.task_id);
  }

  function childFrame(message, toolUse) {
    const nativeId = taskByToolUse.get(toolUse);
    if (!nativeId || !registry.get(nativeId)) return;
    if (message.type !== "assistant") return;
    const content = Array.isArray(message.message?.content) ? message.message.content : [];
    const id = typeof message.message?.id === "string" ? message.message.id : message.uuid;
    const texts = content.filter((block) => block?.type === "text" && text(block.text)).map((block) => block.text);
    if (texts.length && typeof id === "string") {
      const previous = replies.get(nativeId);
      const joined = previous?.id === id ? [previous.text, ...texts].join("\n") : texts.join("\n");
      replies.set(nativeId, { id, text: joined });
      registry.message(nativeId, `message:${id}`, joined);
    }
    for (const block of content) {
      if (block?.type === "tool_use") registry.activity(nativeId, activityLabel?.(block.name, block.input) ?? block.name);
    }
  }

  function toolResults(message) {
    const content = Array.isArray(message.message?.content) ? message.message.content : [];
    for (const block of content) {
      if (block?.type !== "tool_result") continue;
      const nativeId = taskByToolUse.get(block.tool_use_id);
      const entry = nativeId && registry.get(nativeId);
      if (!entry) continue;
      const structured = content.length === 1 ? record(message.tool_use_result) : undefined;
      if (block.is_error !== true && isAsyncLaunchAck(block, structured)) continue;
      // Claude Code reports the model the subagent ran on when the Agent call named none.
      if (!entry.model && text(structured?.resolvedModel)) registry.update(nativeId, { model: resolveModel(structured.resolvedModel) });
      const result = claudeSubagentResultText(block.content).trim();
      settle(nativeId, block.is_error === true ? "failed" : "completed", result || undefined);
    }
  }

  function settle(nativeId, status, result) {
    const entry = registry.update(nativeId, { status, result });
    if (!entry || !result) return;
    // T3 Code shows the result as the child's last message unless the subagent just said it.
    if (entry.status === "completed" && normalized(replies.get(nativeId)?.text) === normalized(result)) return;
    registry.message(nativeId, registry.resultID(nativeId), result);
  }

  return {
    stoppable: (nativeId) => working.has(registry.get(nativeId)?.status),
    working: registry.working,
    settleWorking: registry.settleWorking,
    /** Reads one SDK message; true when it was a subagent's own frame, which is not the parent's. */
    receive(message) {
      if (!record(message)) return false;
      const parent = typeof message.parent_tool_use_id === "string" ? message.parent_tool_use_id : undefined;
      if (message.type === "assistant") {
        for (const block of Array.isArray(message.message?.content) ? message.message.content : []) {
          if (block?.type === "tool_use" && claudeAgentTools.has(block.name)) rememberLaunch(block, parent);
        }
      }
      if (parent) {
        childFrame(message, parent);
        return true;
      }
      if (message.type === "user") toolResults(message);
      if (message.type !== "system" || typeof message.task_id !== "string") return false;
      if (message.subtype === "task_started") {
        started(message);
      } else if (message.subtype === "task_progress") {
        if (!ignoredTasks.has(message.task_id) && registry.get(message.task_id)) {
          registry.update(message.task_id, { status: "running", progress: message.description });
        }
      } else if (message.subtype === "task_notification" && !ignoredTasks.has(message.task_id)) {
        const status = message.status === "completed" ? "completed" : message.status === "stopped" ? "cancelled" : "failed";
        const summary = typeof message.summary === "string" ? claudeSubagentResultText(message.summary).trim() : "";
        settle(message.task_id, status, summary || undefined);
      }
      return false;
    },
  };
}

const normalized = (value) => typeof value === "string" ? value.replace(/\s+/g, " ").trim() : "";

// MARK: Codex

// T3 Code's map from Codex's collab agent states to subagent statuses.
const codexStatuses = {
  pendingInit: "pending", running: "running", interrupted: "interrupted", completed: "completed",
  errored: "failed", shutdown: "cancelled", notFound: "failed",
};
const codexTurnStatuses = { completed: "completed", failed: "failed", interrupted: "interrupted" };

/**
 * Codex's subagents, as CodexAdapterV2 reads them: spawnAgent and subAgentActivity in the parent's turn register
 * them, the other collab tool calls report their states, and each subagent's own thread (its receiver thread) carries
 * its turns, messages and progress. `activityLabel(item)` names what an item does.
 */
export function createCodexSubagents(host, { activityLabel, now } = {}) {
  const registry = createSubagentRegistry(host, { now });
  const parentTurns = new Map();
  // Turns of a child thread that started before its spawnAgent call completed.
  const pendingTurns = new Map();
  const turns = new Map();
  const messages = new Map();
  const answered = new Set();

  function register(threadId, parentTurnId, fields) {
    if (typeof threadId !== "string" || !threadId) return;
    parentTurns.set(threadId, parentTurnId);
    const known = registry.get(threadId);
    if (known) {
      registry.update(threadId, { model: fields.model, effort: fields.effort });
      return;
    }
    registry.update(threadId, { status: "running", ...fields });
    const pending = pendingTurns.get(threadId);
    if (pendingTurns.delete(threadId)) turnStarted(threadId, pending);
  }

  function updateStates(states) {
    for (const [threadId, state] of Object.entries(record(states) ?? {})) {
      const status = codexStatuses[state?.status];
      if (!status || !registry.get(threadId)) continue;
      const entry = registry.update(threadId, { status, result: state.message ?? undefined });
      // The child's own thread normally carries its answer; without it, the reported result stands in.
      if (!working.has(entry.status) && text(state.message) && !answered.has(threadId)) {
        registry.message(threadId, registry.resultID(threadId), state.message);
      }
    }
  }

  function turnStarted(threadId, turn) {
    const reopen = turns.has(threadId);
    turns.set(threadId, turn?.id);
    if (turn?.rootTurnId) parentTurns.set(threadId, turn.rootTurnId);
    registry.update(threadId, { status: "running", reopen });
  }

  function parentItem(method, item, parentTurnId) {
    if (item.type === "subAgentActivity") {
      if (item.kind === "started") register(item.agentThreadId, parentTurnId, { title: item.agentPath });
      else if (item.kind === "interrupted" || item.kind === "completed") {
        if (registry.get(item.agentThreadId)) registry.update(item.agentThreadId, { status: item.kind });
      }
    } else if (item.type === "collabAgentToolCall" && method === "item/completed") {
      if (item.tool === "spawnAgent") {
        for (const threadId of Array.isArray(item.receiverThreadIds) ? item.receiverThreadIds : []) {
          register(threadId, parentTurnId, { prompt: item.prompt ?? undefined, model: item.model ?? undefined,
            effort: item.reasoningEffort ?? undefined });
        }
      }
      updateStates(item.agentsStates);
    }
  }

  function childItem(threadId, method, item) {
    if (item.type === "agentMessage") {
      if (method !== "item/completed") return;
      const value = typeof item.text === "string" && item.text ? item.text : messages.get(item.id);
      messages.delete(item.id);
      if (text(value)) answered.add(threadId);
      registry.message(threadId, `message:${item.id}`, value);
      if (method === "item/completed" && (item.phase == null || item.phase === "final_answer") && text(item.text)) {
        registry.update(threadId, { result: item.text });
      }
      return;
    }
    if (method !== "item/started") return;
    const label = activityLabel?.(item);
    if (label) registry.activity(threadId, label);
    const progress = item.type === "commandExecution" ? item.command
      : item.type === "dynamicToolCall" ? item.tool : item.type === "mcpToolCall" ? label : undefined;
    if (progress && working.has(registry.get(threadId)?.status)) registry.update(threadId, { progress });
  }

  return {
    get: registry.get,
    working: registry.working,
    workingFor: (parentTurnId) => registry.working().filter(({ nativeId }) => parentTurns.get(nativeId) === parentTurnId)
      .map(({ nativeId }) => ({ threadId: nativeId, turnId: turns.get(nativeId) })),
    settleWorking: registry.settleWorking,
    /** Reads one app-server notification; true when it belonged to a subagent's thread. */
    notification(method, params, parentThreadId) {
      if (!record(params) || typeof params.threadId !== "string") return false;
      const item = record(params.item);
      if (params.threadId === parentThreadId) {
        if (item && (method === "item/started" || method === "item/completed")) parentItem(method, item, params.turnId);
        return false;
      }
      const threadId = params.threadId;
      if (method === "turn/started") {
        if (registry.get(threadId)) turnStarted(threadId, params.turn);
        else pendingTurns.set(threadId, params.turn);
        if (pendingTurns.size > 64) pendingTurns.delete(pendingTurns.keys().next().value);
        return true;
      }
      if (!registry.get(threadId)) return false;
      if (method === "item/agentMessage/delta" && typeof params.itemId === "string" && typeof params.delta === "string") {
        // The child's messages arrive whole with item/completed; its deltas only say it has answered.
        const value = (messages.get(params.itemId) ?? "") + params.delta;
        messages.set(params.itemId, value);
        if (text(value)) answered.add(threadId);
      } else if (item && (method === "item/started" || method === "item/completed")) {
        childItem(threadId, method, item);
      } else if (method === "turn/completed") {
        const status = codexTurnStatuses[params.turn?.status];
        if (status) registry.update(threadId, { status });
      }
      return true;
    },
  };
}

// MARK: GitHub Copilot

/**
 * GitHub Copilot's subagents over ACP, as T3 Code's copilotAcp.ts reads them: a tool call whose input names an
 * `agent_type` and a `prompt` is a subagent, Copilot's `subagent.*` session events tie its agent id to that call and
 * settle it, and updates that carry the agent id are the subagent's own.
 */
export function createCopilotSubagents(host, { activityLabel, now } = {}) {
  const registry = createSubagentRegistry(host, { now });
  const taskByAgent = new Map();
  const replies = new Map();
  const last = new Map();
  let segment = 0;

  function flush(nativeId) {
    const reply = replies.get(nativeId);
    replies.delete(nativeId);
    if (!reply?.text.trim()) return;
    last.set(nativeId, reply.text);
    registry.message(nativeId, `message:${reply.id}`, reply.text);
  }

  function settle(nativeId, status, result) {
    flush(nativeId);
    const entry = registry.update(nativeId, { status, result });
    if (!entry || working.has(entry.status) || !text(result)) return;
    if (normalized(last.get(nativeId)) !== normalized(result)) registry.message(nativeId, registry.resultID(nativeId), result);
  }

  return {
    working: registry.working,
    settleWorking: registry.settleWorking,
    /** The subagent a session update from `agentId` belongs to. */
    taskOf: (agentId) => typeof agentId === "string" ? taskByAgent.get(agentId) : undefined,
    /** A tool call of the parent's: a task tool's call registers or settles its subagent. */
    toolCall(tool) {
      const input = record(tool?.rawInput);
      if (typeof tool?.toolCallId !== "string" || typeof input?.agent_type !== "string" ||
          typeof input.prompt !== "string") return false;
      const background = input.mode === "background";
      const status = tool.status === "failed" ? "failed" : tool.status === "completed" && !background ? "completed"
        : "running";
      const output = record(tool.rawOutput)?.content;
      if (!registry.get(tool.toolCallId)) {
        registry.update(tool.toolCallId, { status: "running", prompt: input.prompt, title: input.description, model: input.model });
      }
      if (status === "running") return true;
      settle(tool.toolCallId, status, typeof output === "string" ? output : undefined);
      return true;
    },
    /** A subagent's own tool call. */
    childToolCall(nativeId, tool) {
      flush(nativeId);
      registry.activity(nativeId, activityLabel?.(tool));
    },
    /** A chunk of a subagent's own reply. */
    childText(nativeId, chunk) {
      if (!registry.get(nativeId) || typeof chunk !== "string") return;
      const reply = replies.get(nativeId) ?? { id: `${nativeId}:${++segment}`, text: "" };
      reply.text += chunk;
      replies.set(nativeId, reply);
    },
    /** One of Copilot's raw session events. */
    sessionEvent(event) {
      const data = record(event?.data) ?? {};
      if (event?.type === "subagent.started" && typeof event.agentId === "string" && typeof data.toolCallId === "string") {
        taskByAgent.set(event.agentId, data.toolCallId);
      } else if (event?.type === "subagent.completed" || event?.type === "subagent.failed") {
        if (typeof event.agentId === "string") taskByAgent.delete(event.agentId);
        if (typeof data.toolCallId !== "string") return;
        settle(data.toolCallId, event.type === "subagent.failed" ? "failed" : "completed",
          typeof data.error === "string" ? data.error : undefined);
      }
    },
  };
}

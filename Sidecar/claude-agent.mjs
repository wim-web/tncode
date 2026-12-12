import { execFile, spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { existsSync, readdirSync, readFileSync, statSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { stripVTControlCharacters } from "node:util";
import { query as sdkQuery, resolveSettings as sdkResolveSettings } from "@anthropic-ai/claude-agent-sdk";
import { AgentError, claudeEnvironment, findAgent, launchArguments, programVersion } from "./agent-exec.mjs";
import { withChatInstructions } from "./chat-instructions.mjs";
import { readClaudeCredential } from "./claude-credentials.mjs";
import { claudeCatalogContextWindow, claudeModelID, compileClaudeSelection, modelList } from "./claude-models.mjs";
import { discoverClaudeSkills, planClaudeSkillDispatch, userInvocableSkills } from "./claude-skills.mjs";
import { tokenCount } from "./context-usage.mjs";
import { claudeWindows } from "./limit-windows.mjs";
import { getJSON, LimitsError, limitsFailure } from "./limits-request.mjs";
import { createClaudeSubagents } from "./provider-subagents.mjs";

export { modelList };

// Claude through the user's own Claude Code, driven with the Claude Agent SDK the way T3 Code's Claude provider is
// (ClaudeAdapterV2.ts for threads, ClaudeProvider.ts for status). The SDK always gets the user's `claude`; the copy of
// Claude Code it bundles is never installed into the app.

const notFound = "Claude Agent CLI (`claude`) was not found on PATH.";
const signedOut = "Claude Code is not authenticated. Run `claude auth login` and try again.";
const missingConversation = "No conversation found with session ID:";
// T3 Code's ClaudeConversationNotFoundError.
const conversationNotFound = "Claude Code could not find this conversation to resume. Send the message again to " +
  "continue in a new Claude session with this thread's history.";
const permissionModes = {
  supervised: "default", autoAcceptEdits: "acceptEdits", auto: "auto", fullAccess: "bypassPermissions",
};
// The SDK leaves start-up unbounded; on a loaded machine it takes about a minute.
const bootTimeout = 5 * 60_000;
const mcpTimeout = 90_000;
const interruptTimeout = 10_000;
const closeTimeout = 5_000;
const statusBudget = 28_000;
const probeTimeout = 25_000;
const claudeUsageEndpoint = "https://api.anthropic.com/api/oauth/usage";// request_secret waits up to an hour for the user; Claude's own MCP tool timeout is 60 s.
const mcpToolTimeout = 65 * 60_000;
// T3 Code's CLAUDE_AUTO_COMPACT_RESERVE_TOKENS: Claude Code compacts this far short of its auto-compact window.
const autoCompactReserve = 33_000;
// T3 Code's CLAUDE_AUTO_COMPACT_WINDOW_PATTERN: an instance's Auto-compact after, 100,000 to 1,000,000 tokens.
const autoCompactSettingPattern = /^(?:[1-9]\d{5}|1000000)$/;
// T3 Code's IDLE_COMPACTION_MODES: when an idle thread compacts; Never also answers Claude's resume prompt itself.
const idleCompactionModes = ["onReturn", "beforeCacheExpires", "off"];

/**
 * T3 Code's claudeCompaction.ts: the answers of Claude Code's resume prompt (its `resume_return` dialog) and the
 * question tncode asks with them, in T3 Code's words.
 */
export const resumeCompaction = {
  header: "Resume session",
  compact: "Compact and continue",
  keep: "Keep full history",
  never: "Don't ask again",
  question({ ageMinutes, estimatedTokens }) {
    return `This session is ${idleAge(ageMinutes)} old and uses ${estimatedTokens.toLocaleString("en-US")} tokens. ` +
      "Compact it before continuing?";
  },
};

/** T3 Code's age in the resume question: "1h 5m", or "45m" under an hour. */
function idleAge(minutes) {
  return minutes >= 60 ? `${Math.floor(minutes / 60)}h ${minutes % 60}m` : `${minutes}m`;
}

/** A message that only asks Claude Code to compact (T3 Code's isCompactionCommandMessage): its turn is the compaction. */
export function isCompactionCommand(text) {
  return typeof text === "string" && text.trim().toLowerCase() === "/compact";
}

/**
 * How long Claude keeps the prompt of a model call cached, from what the call wrote to the cache (T3 Code's
 * claudePromptCacheTtlMs): an hour on subscriptions, five minutes on API keys, unknown when it wrote nothing.
 */
export function claudePromptCacheTtlMs(cacheCreation) {
  if (!cacheCreation || typeof cacheCreation !== "object") return undefined;
  if ((tokenCount(cacheCreation.ephemeral_1h_input_tokens) ?? 0) > 0) return 3_600_000;
  if ((tokenCount(cacheCreation.ephemeral_5m_input_tokens) ?? 0) > 0) return 300_000;
  return undefined;
}


/** Claude Code's per-user temp root, where it writes each task's output (T3 Code's claudeTaskOutputRoot). */
export function claudeTaskOutputRoot(env, cwd, platform = process.platform) {
  const uid = process.getuid?.();
  if (uid === undefined) return undefined;
  const fallback = platform === "darwin" ? "/tmp" : env?.TMPDIR || env?.TMP || env?.TEMP || "/tmp";
  const base = env?.CLAUDE_CODE_TMPDIR?.trim() || fallback;
  return resolve(cwd ?? ".", base, `claude-${uid}`);
}

/**
 * The file Claude Code writes a task's output to, `<root>/<project>/<session>/tasks/<task>.output`, as T3 Code's
 * ClaudeTaskOutputTail finds it. The layout is Claude Code's own and may change: then there is none.
 */
export function locateClaudeTaskOutput(root, sessionId, taskId) {
  const name = (value) => typeof value === "string" && /^[A-Za-z0-9._-]{1,200}$/.test(value) && !/^\.\.?$/.test(value);
  if (!root || !name(sessionId) || !name(taskId)) return undefined;
  let projects;
  try { projects = readdirSync(root); } catch { return undefined; }
  for (const project of projects) {
    const candidate = join(root, project, sessionId, "tasks", `${taskId}.output`);
    if (existsSync(candidate)) return candidate;
  }
  return undefined;
}

/**
 * The background shells of one Claude Code process, as T3 Code's ClaudeAdapterV2 keeps its pending background tasks:
 * the `local_bash` tasks of background_tasks_changed, which lists them all, and of the task_started and
 * task_notification around each. A shell a Monitor call started is a monitor. Each is labelled with its description,
 * else its command, and carries the command and, once Claude Code has written it, the file its output goes to.
 * `report` gets [{ id, kind: "command" | "monitor", label, startedAt, command?, outputFile? }] whenever they change.
 * `locateOutput(sessionId, taskId)` finds that file; it is looked for every `retryMs` up to `attempts` times, as T3
 * Code looks for it.
 */
export function claudeBackgroundTasks(report, {
  clock = Date.now, locateOutput = () => undefined, retryMs = 250, attempts = 40,
  schedule = setTimeout, cancel = clearTimeout,
} = {}) {
  // The Bash and Monitor calls, by tool use, and the shells they started, by task: the last 64 of each, as T3 keeps.
  const calls = new Map();
  const shells = new Map();
  // Each shell's output file once found, and how often it was looked for.
  const outputs = new Map();
  const lookups = new Map();
  let tasks = new Map();
  let reported = "[]";
  let session;
  let retry;

  function remember(map, key, value) {
    map.set(key, value);
    for (const oldest of map.keys()) {
      if (map.size <= 64) break;
      map.delete(oldest);
    }
  }

  function task(id, description) {
    const previous = tasks.get(id);
    const call = calls.get(shells.get(id)?.toolUseId);
    const text = typeof description === "string" && description.trim() ? description.trim()
      : shells.get(id)?.description || call?.command || previous?.label || "";
    const command = call?.command || previous?.command;
    const outputFile = outputs.get(id);
    return {
      id, kind: call?.tool === "Monitor" ? "monitor" : previous?.kind ?? "command", label: text.slice(0, 500),
      startedAt: previous?.startedAt ?? clock(), ...(command && { command: command.slice(0, 4000) }),
      ...(outputFile && { outputFile }),
    };
  }

  function locate() {
    let waiting = false;
    for (const [id, entry] of tasks) {
      if (entry.outputFile) continue;
      const tries = lookups.get(id) ?? 0;
      if (tries >= attempts) continue;
      remember(lookups, id, tries + 1);
      let path;
      try { path = locateOutput(shells.get(id)?.sessionId ?? session, id); } catch { path = undefined; }
      if (typeof path === "string" && path) {
        remember(outputs, id, path);
        tasks.set(id, { ...entry, outputFile: path });
      } else {
        waiting = true;
      }
    }
    if (!waiting || retry) return;
    retry = schedule(() => {
      retry = undefined;
      flush();
    }, retryMs);
    retry?.unref?.();
  }

  function flush() {
    locate();
    const list = Array.from(tasks.values()).sort((a, b) => a.startedAt - b.startedAt);
    const json = JSON.stringify(list);
    if (json === reported) return;
    reported = json;
    report(list);
  }

  function receive(message) {
    if (typeof message?.session_id === "string" && message.session_id) session = message.session_id;
    if (message?.type === "assistant" && !message.parent_tool_use_id) {
      for (const block of Array.isArray(message.message?.content) ? message.message.content : []) {
        if (block?.type !== "tool_use" || !["Bash", "Monitor"].includes(block.name) || typeof block.id !== "string") continue;
        const command = typeof block.input?.command === "string" ? block.input.command.trim() : "";
        remember(calls, block.id, { tool: block.name, command });
      }
      return;
    }
    if (message?.type !== "system") return;
    const id = message.task_id;
    if (message.subtype === "background_tasks_changed") {
      if (!Array.isArray(message.tasks)) return;
      const next = new Map();
      for (const entry of message.tasks) {
        if (entry?.task_type !== "local_bash" || entry.ambient === true || typeof entry.task_id !== "string" ||
            !entry.task_id) continue;
        next.set(entry.task_id, task(entry.task_id, entry.description));
      }
      tasks = next;
    } else if (typeof id !== "string" || !id) {
      return;
    } else if (message.subtype === "task_started") {
      if (message.task_type !== "local_bash" || message.ambient === true || message.skip_transcript === true) return;
      remember(shells, id, {
        toolUseId: typeof message.tool_use_id === "string" ? message.tool_use_id : undefined,
        description: typeof message.description === "string" ? message.description.trim() : "",
        sessionId: typeof message.session_id === "string" && message.session_id ? message.session_id : session,
      });
      if (message.is_backgrounded !== true) return;
      tasks.set(id, task(id, message.description));
    } else if (message.subtype === "task_updated") {
      const status = message.patch?.status;
      if (["completed", "failed", "killed"].includes(status)) tasks.delete(id);
      else if (message.patch?.is_backgrounded === true && shells.has(id)) tasks.set(id, task(id, message.patch.description));
      else return;
    } else if (message.subtype === "task_notification") {
      tasks.delete(id);
    } else {
      return;
    }
    flush();
  }

  /** The process ended, and its shells with it. */
  function clear() {
    if (retry) cancel(retry);
    retry = undefined;
    tasks = new Map();
    flush();
  }

  return { receive, clear, ids: () => [...tasks.keys()] };
}

const forkTimeout = 30_000;

/**
 * The SDK's forkSession, as T3 Code's ClaudeAdapterV2.forkThread calls it: Claude Code's session `session` copied
 * under a new id, up to and including the message `cursor` when given. Resolves with the new session's id. The SDK
 * finds session files through CLAUDE_CONFIG_DIR, so it runs in a process with the thread's environment, as T3 Code
 * runs it in a worker for an instance with a config folder of its own.
 */
export function forkClaudeSession({ session, cursor, cwd, env }) {
  const script = fileURLToPath(new URL("./claude-session-fork.mjs", import.meta.url));
  return new Promise((resolveFork, reject) => {
    execFile(process.execPath, [script, session, cwd, ...(cursor ? [cursor] : [])],
      { env, timeout: forkTimeout, maxBuffer: 1024 * 1024 }, (error, stdout) => {
        if (error) return reject(new AgentError("fork_failed", "Claude Code could not copy the conversation."));
        try {
          const forked = JSON.parse(stdout).session;
          if (typeof forked !== "string" || !forked) throw new Error();
          resolveFork(forked);
        } catch {
          reject(new AgentError("fork_failed", "Claude Code could not copy the conversation."));
        }
      });
  });
}

/**
 * Opens a thread on Claude Code (see agent-worker.mjs for the AgentSession contract). `overrides` replaces the SDK's
 * `query` and `resolveSettings`, `forkSession`, `findAgent` and `programVersion` in tests; the app never passes it.
 */
export async function open(options, overrides = {}) {
  const { cwd, model, effort, modelOptions, permission, mcp, host } = options;
  const selection = compileClaudeSelection({ model, effort, modelOptions });
  const runtime = options.runtime ?? {};
  const sdk = { query: sdkQuery, resolveSettings: sdkResolveSettings, forkSession: forkClaudeSession, ...overrides };
  const clock = overrides.now ?? Date.now;
  // The instance's Compact idle threads, resolved against Settings › Providers › Advanced, for the resume prompt.
  const idleCompaction = idleCompactionModes.includes(runtime.idleCompaction) ? runtime.idleCompaction : "onReturn";
  const program = locate(runtime, cwd, overrides);
  const launch = parseLaunchArguments(runtime.launchArgs);
  const env = claudeEnvironment(runtime, program.folders);
  const userHome = runtime.env?.HOME || homedir();
  const configHome = claudeHome(env, userHome);

  let sessionID = options.session ?? randomUUID();
  // Whether Claude Code may already hold the conversation, so the next query resumes it. A new session holds one
  // once it took a message: only then is it saved for the thread, so a thread that reopens before its first message
  // reached Claude Code starts a session instead of resuming one that never existed.
  let resumable = Boolean(options.session);
  let unsaved = !options.session;
  // T3 Code's missingNativeThreads: Claude Code did not have the conversation it was asked to resume, so the next
  // query starts a new one, which the worker gives the thread's history. It lasts until that one took a message.
  let lost = false;
  // What stopped prepare() from starting Claude Code, for the turn it ran ahead of to report.
  let startFailure;
  let setup;
  let policy;
  let announcedDowngrade = false;
  let live;
  let closing = Promise.resolve();
  let current;
  let closed = false;
  const askHost = oneAtATime();
  // How full the context is, as T3 Code's ClaudeAdapterV2 reads it: the root model call's usage while it streams, the
  // count Claude reports after compacting, and the model's window: the catalog's (claudeContextWindow), else the one a
  // result's modelUsage reported for the model this thread sends, here or in an earlier thread (`contextWindows`).
  const catalogWindow = claudeCatalogContextWindow({ model, modelOptions });
  const context = { stream: undefined, compacted: undefined, windows: new Map(Object.entries(options.contextWindows ?? {})) };
  let autoCompactWindow;
  // How long the thread sat idle when the user chose Compact and continue at Claude's resume prompt: the compaction
  // that follows reads as T3 Code's "Context compacted after {age} idle".
  let resumedIdleAge;
  // Claude's own subagents (its Agent tool), each a child thread in tncode, as T3 Code's ClaudeAdapterV2 tracks them.
  const subagents = createClaudeSubagents(host, { parentModel: model, resolveModel: claudeModelID, activityLabel });
  // Its background shells and monitors, which the app shows while they run.
  const outputRoot = claudeTaskOutputRoot(env, cwd);
  const backgroundTasks = claudeBackgroundTasks((tasks) => host.backgroundTasks?.(tasks), {
    clock, locateOutput: overrides.locateTaskOutput ?? ((session, id) => locateClaudeTaskOutput(outputRoot, session, id)),
  });

  function launchSetup() {
    setup ??= readLaunchSetup(launch, { cwd, userHome });
    return setup;
  }

  // The skills Claude Code loads here, read again for each message as T3 Code does, so a new one works at once.
  function skills() {
    try {
      return discoverClaudeSkills({
        cwd, home: runtime.home?.trim() ? configHome : undefined, env: runtime.env ?? process.env, userHome,
        addDirectories: launch.directories.map((path) => launchPath(path, { cwd, userHome })),
        pluginDirectories: launch.plugins.map((path) => launchPath(path, { cwd, userHome })),
      });
    } catch {
      return [];
    }
  }

  function skillsByName() {
    return new Map(userInvocableSkills(skills()).map((skill) => [skill.name, skill]));
  }

  async function permissionPolicy() {
    if (policy) return policy;
    const flags = launch.flags;
    const skip = "dangerously-skip-permissions" in flags &&
      [null, "true"].includes(flags["dangerously-skip-permissions"]);
    let mode = typeof flags["permission-mode"] === "string" ? flags["permission-mode"]
      : skip ? "bypassPermissions" : permissionModes[permission] ?? "default";
    let downgraded = false;
    if (mode === "bypassPermissions") {
      const availability = await bypassAvailability({
        cwd, home: configHome, customHome: Boolean(runtime.home), launchSettings: launchSetup().settings, sdk,
      }).catch(() => ({ bypassDisabled: true, autoDisabled: false }));
      if (availability.bypassDisabled) {
        mode = availability.autoDisabled ? "default" : "auto";
        downgraded = true;
      }
    }
    policy = { mode, downgraded };
    return policy;
  }

  async function canUseTool(toolName, input, { signal, toolUseID, agentID, decisionReason, matchedAskRule, title, description }) {
    const turn = current;
    const cancelled = { behavior: "deny", message: "User cancelled tool execution.", interrupt: true, toolUseID };
    if (!turn || turn.done || !turn.live || (turn.waitingForTasks && !canRequestApproval(turn, agentID))) {
      return { behavior: "deny", message: "tncode has no active turn for this tool request.", toolUseID };
    }
    if (toolName === "AskUserQuestion") {
      const questions = claudeQuestions(input);
      if (!questions.length) {
        return { behavior: "deny", message: "AskUserQuestion needs at least one question.", toolUseID };
      }
      const result = await askHost(() => (signal.aborted || turn.stopping
        ? { status: "cancelled" } : host.ask(questions.map(({ question }) => question), signal)));
      if (result?.status === "answered" && !signal.aborted && !turn.stopping) {
        const answers = {};
        for (const [index, { key }] of questions.entries()) {
          const answer = result.answers?.find(({ questionID }) => questionID === String(index + 1));
          answers[key] = Array.isArray(answer?.selected) ? answer.selected.join(", ") : answer?.text ?? "";
        }
        return { behavior: "allow", updatedInput: { questions: input.questions, answers }, toolUseID };
      }
      if (result?.status === "declined" && !signal.aborted) {
        return { behavior: "deny", message: "The user declined to answer.", toolUseID };
      }
      return cancelled;
    }
    // Claude Code's removal check in bypass mode: T3 Code rejects the command with the warning instead of asking.
    const reason = stripVTControlCharacters(decisionReason ?? "").trim();
    if (toolName === "Bash" && (turn.live.mode ?? policy.mode) === "bypassPermissions" && matchedAskRule === undefined &&
        (/^Dangerous rm(?:dir)?\b/i.test(reason) || /\bdangerous removal\b/i.test(reason) ||
         reason === "This shell -c script runs rm and could not be checked" ||
         reason === "A permission rule denies a command in this shell -c script")) {
      return {
        behavior: "deny",
        message: "Claude Code's removal safety check denied this command; the user did not reject it. The command did " +
          "not run. Do not bypass the check by splitting the removal, putting it in a script, or using another tool or " +
          "shell. If the warning below supplies a safe rewrite, use it and let the same check evaluate it. Otherwise " +
          "continue the rest of the task without the removal and tell the user what you needed to delete and why. " +
          `Warning: ${reason}`,
        toolUseID,
      };
    }
    const request = { tool: toolName, details: approvalDetails(toolName, input, description) };
    if (typeof title === "string" && title.trim()) request.title = title.trim();
    const approved = await askHost(() => (signal.aborted || turn.stopping ? false : host.approve(request)));
    if (signal.aborted || turn.stopping) return { ...cancelled, decisionClassification: "user_reject" };
    return approved
      ? { behavior: "allow", updatedInput: input, toolUseID, decisionClassification: "user_temporary" }
      : { behavior: "deny", message: "User declined tool execution.", toolUseID, decisionClassification: "user_reject" };
  }

  /**
   * Claude Code's resume prompt (its `resume_return` dialog), which it raises when a long-idle, large conversation
   * resumes, as T3 Code's onUserDialog answers it: Never in Compact idle threads keeps the history without asking, and
   * so does a turn that compacts anyway; otherwise the user picks in tncode's question card. Don't ask again tells
   * Claude Code to stop asking and the app to stop offering Compact before sending for this instance.
   */
  async function onUserDialog(request, { signal } = {}) {
    if (request?.dialogKind !== "resume_return") return { behavior: "cancelled" };
    const turn = current;
    if (idleCompaction === "off" || turn?.compacts) return { behavior: "completed", result: "continue" };
    if (!turn || turn.done || turn.stopping) return { behavior: "cancelled" };
    const whole = (value) => (typeof value === "number" && Number.isFinite(value) ? Math.max(0, Math.floor(value)) : 0);
    const ageMinutes = whole(request.payload?.sessionAgeMinutes);
    const prompt = resumeCompaction.question({ ageMinutes, estimatedTokens: whole(request.payload?.estimatedTokens) });
    const result = await askHost(() => (signal?.aborted || turn.stopping ? { status: "cancelled" } : host.ask([{
      header: resumeCompaction.header,
      prompt,
      options: [
        { label: resumeCompaction.compact, description: "Resume with a summary and use fewer tokens." },
        { label: resumeCompaction.keep, description: "Resume without changing the conversation." },
        { label: resumeCompaction.never, description: "Keep full history and skip future resume prompts." },
      ],
      multiSelect: false,
    }], signal)));
    if (result?.status !== "answered" || signal?.aborted || turn.stopping) return { behavior: "cancelled" };
    const selected = result.answers?.find(({ questionID }) => questionID === "1")?.selected?.[0];
    if (selected === resumeCompaction.compact) {
      resumedIdleAge = idleAge(ageMinutes);
      return { behavior: "completed", result: "compact" };
    }
    if (selected === resumeCompaction.never) {
      host.resumeCompactionDismissed?.();
      return { behavior: "completed", result: "never" };
    }
    return { behavior: "completed", result: "continue" };
  }

  // Where Claude Code compacts on its own, read again for each turn as T3 Code does.
  function readAutoCompactWindow() {
    autoCompactWindow = claudeAutoCompactWindow({
      cwd, home: configHome, userHome, launchSettings: launchSetup().settings, env, model: selection.model,
      setting: runtime.autoCompactWindow,
    });
  }

  function startQuery({ resume }) {
    const { settings: launchSettings, append, extraArgs, directories, plugins } = launchSetup();
    readAutoCompactWindow();
    // The chosen Fast Mode, Ultracode and Thinking go over the --settings launch argument, as in T3 Code, and so does
    // the instance's Auto-compact after.
    const settings = claudeQuerySettings(launchSettings, selection.settings, runtime.autoCompactWindow);
    const input = inputQueue();
    const handle = {
      input, resumed: resume, ended: false, answered: false, missing: false, stderr: "", exited: Promise.resolve(),
    };
    const queryOptions = {
      cwd,
      model: selection.model,
      ...(selection.effort && { effort: selection.effort }),
      permissionMode: policy.mode,
      ...(policy.mode === "bypassPermissions" && { allowDangerouslySkipPermissions: true }),
      // Always installed, as T3 Code does: AskUserQuestion and Claude's own ask rules come through it in every mode.
      canUseTool,
      // T3 Code renders Claude Code's resume prompt, the one dialog it declares.
      onUserDialog,
      supportedDialogKinds: ["resume_return"],
      includePartialMessages: true,
      // A subagent's own words, for its child thread; the parent's reply leaves them out.
      forwardSubagentText: true,
      promptSuggestions: false,
      pathToClaudeCodeExecutable: program.path,
      env,
      // The --append-system-prompt launch arguments, then what tncode adds.
      systemPrompt: { type: "preset", preset: "claude_code", append: withChatInstructions(append) },
      tools: { type: "preset", preset: "claude_code" },
      settingSources: ["user", "project", "local"],
      ...(mcp?.length && { allowedTools: mcp.map(({ name }) => `mcp__${name}__*`) }),
      ...(resume ? { resume: sessionID } : { sessionId: sessionID }),
      ...(settings && { settings }),
      ...(directories.length && { additionalDirectories: directories }),
      ...(plugins.length && { plugins: plugins.map((path) => ({ type: "local", path })) }),
      ...(Object.keys(extraArgs).length && { extraArgs }),
      spawnClaudeCodeProcess: (spawnOptions) => {
        const child = spawnClaudeCode(spawnOptions, (text) => { handle.stderr = (handle.stderr + text).slice(-4000); });
        handle.exited = child.exited;
        return child;
      },
    };
    handle.query = withoutShadowedWarning(() => sdk.query({ prompt: input, options: queryOptions }));
    handle.done = consume(handle);
    return handle;
  }

  async function consume(handle) {
    try {
      for await (const message of handle.query) {
        handle.answered = true;
        if (message?.type === "system" && message.subtype === "init") handle.mode = message.permissionMode;
        if (message?.type === "result" && message.subtype !== "success" &&
            message.errors?.some((error) => String(error).startsWith(missingConversation))) markMissing(handle);
        trackContext(message);
        // Every subagent and background task frame counts, also those of one that outlives the turn.
        if (live === handle || current?.live === handle) {
          subagents.receive(message);
          backgroundTasks.receive(message);
        }
        if (current?.live === handle) receive(current, message);
      }
    } catch (error) {
      handle.error = error;
    } finally {
      handle.ended = true;
      handle.input.close();
      // Claude Code's subagents and background tasks end with its process: stopped by tncode, or lost with it.
      if (handle.answered) subagents.settleWorking(handle.closing ? "cancelled" : "failed");
      backgroundTasks.clear();
      if (handle.stderr.includes(missingConversation)) markMissing(handle);
      if (live === handle) live = undefined;
      if (current?.live === handle && !current.stopping) current.finish({ error: endedError(handle) });
    }
  }

  /** Claude Code reported that it has no conversation for the session; one it was asked to resume is lost. */
  function markMissing(handle) {
    handle.missing = true;
    if (handle.resumed) lost = true;
  }

  // Sends the bearer token over the CLI's stdin once it is up, as T3 Code does, so it stays out of argv and env.
  async function ready(handle, signal) {
    // A Claude Code that exits while starting fails at once instead of at the start-up deadline.
    const exited = handle.done.then(() => Promise.reject(handle.error ?? new Error("Claude Code exited.")));
    await within(Promise.race([handle.query.initializationResult(), exited]), bootTimeout, signal,
      "Claude Code did not start in time.");
    if (!mcp?.length) return;
    const servers = Object.fromEntries(mcp.map(({ name, type, url, headers }) =>
      [name, { type: type ?? "http", url, headers, timeout: mcpToolTimeout }]));
    try {
      await within(handle.query.setMcpServers(servers), mcpTimeout, signal);
    } catch (error) {
      // Claude carries on without tncode's tools, as T3 Code's does.
      if (signal?.aborted) throw error;
    }
  }

  /** `lossKnown` says the worker read `lostSession` as true for the turn this query is for. */
  async function ensureQuery(signal, { lossKnown = false } = {}) {
    await closing;
    // A query that found its conversation gone ends; the turn goes on in a new one.
    if (live && !live.ended && live.missing && live.resumed) await closeQuery(live);
    if (live && !live.ended) return live;
    await permissionPolicy();
    // T3 Code's resume fallback: the conversation is gone, so this turn starts a new one under a new session id.
    if (lost && resumable) {
      // A loss found only after the worker put the prompt together fails this turn, so that the conversation does
      // not go on without the thread's history: the message sent again takes it along.
      if (!lossKnown) throw new AgentError("conversation_not_found", conversationNotFound);
      sessionID = randomUUID();
      resumable = false;
      unsaved = true;
    }
    const handle = startQuery({ resume: resumable });
    try {
      await ready(handle, signal);
    } catch (error) {
      await closeQuery(handle);
      // As T3 Code does, the turn fails and says so; the message sent again continues with the thread's history.
      if (handle.missing && handle.resumed && !signal?.aborted) {
        throw Object.assign(new AgentError("conversation_not_found", conversationNotFound), { handle });
      }
      throw Object.assign(error, { handle });
    }
    if (closed) {
      await closeQuery(handle);
      throw new AgentError("aborted", "Stopped.");
    }
    live = handle;
    return handle;
  }

  /**
   * Starts Claude Code on the saved conversation before the worker puts the turn's prompt together. A conversation
   * Claude Code no longer has is then known for this turn, which starts a new one with the thread's history, instead
   * of failing and leaving that to the message sent again. Only a query that resumes has something to find out.
   */
  function prepare() {
    startFailure = undefined;
    if (current || closed || lost || !resumable || (live && !live.ended)) return undefined;
    return ensureQuery().then(() => {}, (error) => {
      if (!lost) startFailure = error;
    });
  }

  /** The turn's message is on its way to the query `handle`: Claude Code keeps the conversation from here on. */
  function claimSession(handle) {
    resumable = true;
    if (!handle.resumed) lost = false;
    if (!unsaved) return;
    unsaved = false;
    host.saveSession(sessionID);
  }

  function closeQuery(handle) {
    handle.closing = true;
    if (live === handle) live = undefined;
    handle.input.close();
    try { handle.query.close(); } catch { /* already closed */ }
    const done = Promise.all([handle.done, handle.exited]);
    closing = within(done, closeTimeout).catch(() => {});
    return closing;
  }

  // Every root message counts, also those of a prompt Claude started on its own, such as a finished background task.
  function trackContext(message) {
    if (!message || typeof message !== "object") return;
    if (message.type === "stream_event" && !message.parent_tool_use_id) {
      const event = message.event;
      if (event?.type === "message_start") {
        // When the call went out, which starts its prompt cache's lifetime (T3 Code's streamUsage.requestedAt).
        context.stream = { messageId: event.message?.id, usage: event.message?.usage ?? {}, requestedAt: clock() };
        reportContext(context.stream.usage, context.stream.requestedAt);
      } else if (event?.type === "message_delta" && context.stream?.usage && event.usage) {
        context.stream.usage = mergeStreamUsage(context.stream.usage, event.usage);
        reportContext(context.stream.usage, context.stream.requestedAt);
      }
    } else if (message.type === "assistant" && !message.parent_tool_use_id && message.message?.usage &&
               message.message.model !== "<synthetic>") {
      const snapshot = message.message.usage;
      const stream = context.stream;
      if (!stream || stream.messageId !== message.message.id) {
        context.stream = { messageId: message.message.id, usage: snapshot };
        reportContext(snapshot);
      } else if (stream.usage && claudeContextTokens(stream.usage).input <= 0 && claudeContextTokens(snapshot).input > 0) {
        stream.usage = {
          ...snapshot,
          output_tokens: Math.max(tokenCount(snapshot.output_tokens) ?? 0, tokenCount(stream.usage.output_tokens) ?? 0),
        };
        reportContext(stream.usage, stream.requestedAt);
      }
    } else if (message.type === "system" && message.subtype === "compact_boundary") {
      if (context.stream) context.stream.usage = null;
      const after = tokenCount(message.compact_metadata?.post_tokens);
      const before = tokenCount(message.compact_metadata?.pre_tokens);
      context.compacted = after > 0 ? after : undefined;
      // T3 Code's completed compaction item, then the count as the turn's usage, which is the newer of the two.
      host.contextCompaction?.(context.compacted, {
        ...(before > 0 && { beforeTokens: before }), ...(resumedIdleAge && { idleAge: resumedIdleAge }),
      });
      resumedIdleAge = undefined;
      if (context.compacted !== undefined) reportContext(context.compacted);
    } else if (message.type === "conversation_reset") {
      if (context.stream) context.stream.usage = null;
      context.compacted = 0;
      reportContext(0);
    } else if (message.type === "result") {
      let windowChanged = false;
      for (const [model, entry] of Object.entries(message.modelUsage ?? {})) {
        const window = tokenCount(entry?.contextWindow);
        if (!window || context.windows.get(model) === window) continue;
        context.windows.set(model, window);
        host.contextWindow?.(model, window);
        windowChanged = true;
      }
      const usage = context.stream?.usage ?? context.compacted;
      if (windowChanged && usage != null) reportContext(usage, context.stream?.requestedAt);
    }
  }

  /** The window of the model this thread runs on: the catalog's, else the one reported for the model id it sends. */
  function contextWindow() {
    return catalogWindow ?? context.windows.get(selection.model);
  }

  // A count stands for itself (after compacting); a usage counts the whole input and the output of the model call,
  // and says how long Claude keeps its prompt cached: from `requestedAt`, when the call went out, the cache lasts
  // until `promptCacheExpiresAt` (T3 Code's claudeProviderTurnTokenUsage).
  function reportContext(usage, requestedAt) {
    let usedTokens = usage;
    let cacheTtl;
    if (typeof usage !== "number") {
      const tokens = claudeContextTokens(usage);
      if (tokens.input <= 0) return;
      context.compacted = undefined;
      usedTokens = tokens.used;
      cacheTtl = claudePromptCacheTtlMs(usage.cache_creation);
    }
    const maxTokens = contextWindow();
    host.contextUsage?.({
      usedTokens, maxTokens, autoCompactThreshold: claudeAutoCompactThreshold(autoCompactWindow, maxTokens),
      ...(cacheTtl && { promptCacheTtlMs: cacheTtl }),
      ...(cacheTtl && requestedAt && { promptCacheExpiresAt: requestedAt + cacheTtl }),
    });
  }

  function receive(turn, message) {
    if (!message || typeof message !== "object" || turn.done || turn.stopping) return;
    const echoed = echoedPrompts(message);
    acceptSteers(turn, message, echoed);
    // Output Claude started for another prompt, such as a finished background task, is not this turn's.
    if (echoed.length && !echoed.some((uuid) => turn.prompts.has(uuid))) return;
    if (message.type === "system") return receiveSystem(turn, message);
    if (message.type === "result") return receiveResult(turn, message, echoed);
    if (message.parent_tool_use_id) return;
    if (message.type === "assistant") {
      // T3 Code's nativeMessageCursor: the turn ends at Claude's last message, where a fork cuts the session.
      if (typeof message.uuid === "string" && message.uuid) turn.cursor = message.uuid;
      const content = Array.isArray(message.message?.content) ? message.message.content : [];
      for (const block of content) {
        if (block?.type === "tool_use" && typeof block.id === "string" && ["Bash", "Agent", "Task"].includes(block.name)) {
          turn.taskCalls.add(block.id);
        }
      }
      if (!turn.waitingForTasks) assistantMessage(turn, message);
    } else if (message.type === "stream_event" && !turn.waitingForTasks) {
      streamEvent(turn, message.event);
    }
  }

  function receiveSystem(turn, message) {
    if (message.subtype === "status") return receiveStatus(turn, message);
    if (message.subtype !== "api_retry") return receiveTask(turn, message);
    if (turn.retried) return;
    turn.retried = true;
    const name = String(message.error ?? "error").replaceAll("_", " ");
    host.notice("warning", `Claude API ${name}. Retrying (attempt ${message.attempt} of ${message.max_retries}).`);
  }

  function receiveTask(turn, message) {
    const id = message.run_id;
    if (typeof id !== "string" || !id) return;
    if (message.subtype === "task_started") {
      if (!["local_bash", "local_agent"].includes(message.task_type) || message.parent_task_id ||
          message.ambient || message.skip_transcript || !turn.taskCalls.delete(message.tool_use_id)) return;
      const tasks = turn.waitingForTasks ? turn.unattributedTasks : turn.tasks;
      tasks.set(id, {
        state: message.is_backgrounded === true ? "background" : "foreground",
        agentId: message.task_type === "local_agent" ? message.task_id : undefined,
      });
      return;
    }
    const tasks = turn.tasks.has(id) ? turn.tasks : turn.unattributedTasks;
    const task = tasks.get(id);
    if (!task) return;
    if (message.subtype === "task_updated" && message.patch?.is_backgrounded === true && task.state === "foreground") {
      task.state = "background";
    } else if (message.subtype === "task_notification") {
      if (task.state !== "foreground" && !message.ambient && !message.skip_transcript &&
          ["completed", "failed"].includes(message.status)) {
        task.state = "notified";
      } else {
        tasks.delete(id);
        if (turn.waitingForTasks && !hasBackgroundTasks(turn) && !turn.steers.size) turn.finish({});
      }
    }
  }

  // Claude Code hands every queued notification to the model with the main thread's next request ("requesting";
  // subagents' requests send none): folded into the running turn between tool rounds, or as the prompt of the turn it
  // starts. A folded notification gets no result of its own, so waiting for one would keep the turn open for good.
  function receiveStatus(turn, message) {
    if (message.status !== "requesting") return;
    for (const tasks of [turn.tasks, turn.unattributedTasks]) {
      for (const task of tasks.values()) if (task.state === "notified") task.state = "delivered";
    }
  }

  function hasBackgroundTasks(turn) {
    return Array.from(turn.tasks.values()).some((task) => task.state !== "foreground");
  }

  function canRequestApproval(turn, agentID) {
    const tasks = Array.from(turn.tasks.values());
    if (agentID != null && tasks.some((task) => task.agentId === agentID && task.state === "background")) return true;
    if (!tasks.some(isFinishedTask)) return false;
    return agentID == null || Array.from(turn.unattributedTasks.values()).some((task) => task.agentId === agentID);
  }

  function isFinishedTask(task) {
    return task?.state === "notified" || task?.state === "delivered";
  }

  function receiveResult(turn, message, echoed) {
    const notification = message.origin?.kind === "task-notification";
    const completed = notification && isFinishedTask(turn.tasks.get(message.origin.runId));
    const peer = message.origin?.kind === "peer";
    const sender = message.origin?.senderTaskId;
    const taskReply = completed || (peer && sender && Array.from(turn.tasks.values()).some(
      (task) => task.state !== "foreground" && task.agentId === sender));
    if (completed) turn.tasks.delete(message.origin.runId);
    if (taskReply || echoed.length) {
      for (const [id, task] of turn.unattributedTasks) turn.tasks.set(id, task);
    }
    turn.unattributedTasks.clear();
    turn.taskCalls.clear();
    // The model read these with the request this result ends; Claude Code starts no turn for them.
    for (const [id, task] of turn.tasks) if (task.state === "delivered") turn.tasks.delete(id);
    if (!echoed.length && (turn.waitingForTasks ? !taskReply : notification || peer)) {
      if (turn.waitingForTasks && !hasBackgroundTasks(turn) && !turn.steers.size) turn.finish({});
      return;
    }
    const error = turn.live?.missing && turn.live.resumed ? conversationNotFound : resultError(message, turn.failureHint);
    const pendingTasks = hasBackgroundTasks(turn);
    // The result identifies the task Claude answered. Earlier unlabelled text may belong to other tasks.
    const hasReply = turn.segments.some((segment) => segment.trim());
    if (!error && !turn.compacts && typeof message.result === "string" && message.result.trim() &&
        ((taskReply && turn.waitingForTasks) || (pendingTasks && !hasReply))) {
      turn.segments.push(message.result);
      turn.emitText();
    }
    turn.result = message;
    if (!error && pendingTasks) turn.waitingForTasks = true;
    // Claude answers a steer it has not read yet as its next turn, whose result then ends this one.
    if (!error && turn.steers.size && (echoed.length || taskReply)) {
      turn.held = message;
      return;
    }
    if (error || !pendingTasks) turn.finish(error ? { error } : {});
  }

  function acceptSteers(turn, message, echoed) {
    if (!turn.steers.size) return;
    const lifecycle = message.type === "command_lifecycle" && typeof message.command_uuid === "string"
      ? { uuid: message.command_uuid, state: message.state } : undefined;
    const accepted = lifecycle ? (lifecycle.state === "started" ? [lifecycle.uuid] : []) : echoed;
    for (const uuid of accepted) {
      if (!turn.steers.delete(uuid)) continue;
      turn.held = undefined;
      turn.waitingForTasks = false;
    }
    if (lifecycle && ["cancelled", "discarded", "refused"].includes(lifecycle.state) && turn.steers.has(lifecycle.uuid)) {
      const text = turn.steers.get(lifecycle.uuid);
      turn.steers.delete(lifecycle.uuid);
      host.notice("warning", `Claude did not read your steer. Resend it if needed: "${text}"`);
      if (!turn.steers.size && (turn.held || turn.waitingForTasks) && !hasBackgroundTasks(turn)) turn.finish({});
    }
  }

  function streamEvent(turn, event) {
    if (event?.type === "message_start") {
      turn.blocks.clear();
      if (event.message?.id) turn.streamed.add(event.message.id);
    } else if (event?.type === "content_block_start" && event.content_block?.type === "text") {
      turn.blocks.set(event.index, turn.segments.push(event.content_block.text ?? "") - 1);
      turn.emitText();
    } else if (event?.type === "content_block_delta" && event.delta?.type === "text_delta") {
      const segment = turn.blocks.get(event.index);
      if (segment === undefined) return;
      turn.segments[segment] += event.delta.text ?? "";
      turn.emitText();
    }
  }

  function assistantMessage(turn, message) {
    // T3 Code drops the output of the `/compact` command itself.
    if (turn.compacts && "local_command_source" in message) return;
    const content = Array.isArray(message.message?.content) ? message.message.content : [];
    for (const block of content) {
      if (block?.type === "tool_use") turn.onActivity?.(activityLabel(block.name, block.input));
    }
    const texts = content.filter((block) => block?.type === "text" && typeof block.text === "string")
      .map(({ text }) => text);
    // An API failure arrives as an assistant message whose text is the error; the result reports it.
    if (message.error) {
      turn.failureHint = texts.join("\n").trim() || undefined;
      return;
    }
    // Text streamed as deltas is already in; this covers messages Claude Code makes up without streaming.
    if (turn.streamed.has(message.message?.id) || !texts.length) return;
    turn.segments.push(...texts);
    turn.emitText();
  }

  async function stopTurn(turn) {
    if (turn.stopping || turn.done) return;
    turn.stopping = true;
    const unread = [...turn.steers.values()];
    turn.steers.clear();
    const handle = turn.live;
    if (handle && !handle.ended) {
      // As T3 Code does: interrupt, then close; the next turn resumes the conversation in a new process.
      await within(Promise.resolve().then(() => handle.query.interrupt()), interruptTimeout).catch(() => {});
      await closeQuery(handle);
    }
    for (const text of unread) {
      host.notice("warning", "Claude did not confirm reading your steer before Stop. It may not have been delivered. " +
        `Resend it if needed: "${text}"`);
    }
    // A turn still starting Claude Code has no prompt out yet; its own abort handling ends it.
    turn.finish?.({});
  }

  async function turn({ text, images = [], mentions, onText, onActivity, signal }) {
    if (closed) return { text: "", error: "This conversation is closed." };
    // What the worker read before it put this turn's prompt together.
    const lossKnown = lost;
    const run = {
      uuid: randomUUID(), prompts: new Set(), steers: new Map(), segments: [], blocks: new Map(), streamed: new Set(),
      taskCalls: new Set(), tasks: new Map(), unattributedTasks: new Map(), waitingForTasks: false,
      onActivity, done: false, stopping: false, retried: false,
      // `/compact` alone: the turn is the compaction, and Claude Code's echo of its local command is no reply.
      compacts: isCompactionCommand(text) && !images.length,
    };
    run.prompts.add(run.uuid);
    // T3 Code reads each turn's stream and compaction afresh; the window and the reading it last sent stay.
    context.stream = undefined;
    context.compacted = undefined;
    let lastText = "";
    run.reply = () => {
      const reply = run.segments.filter((segment) => segment.trim()).join("\n\n");
      if (reply || run.compacts || run.result?.subtype !== "success" || run.result.is_error) return reply;
      return typeof run.result.result === "string" ? run.result.result : "";
    };
    run.emitText = () => {
      const reply = run.reply();
      if (reply === lastText) return;
      lastText = reply;
      onText?.(reply);
    };
    current = run;
    try {
      let handle;
      try {
        await permissionPolicy();
        if (policy.downgraded && !announcedDowngrade) {
          announcedDowngrade = true;
          host.notice("warning", "tncode could not confirm Claude bypass permissions here, so Full access is running " +
            "with approval checks.");
        }
        if (startFailure) {
          const failure = startFailure;
          startFailure = undefined;
          throw failure;
        }
        handle = await ensureQuery(signal, { lossKnown });
        readAutoCompactWindow();
      } catch (error) {
        if (signal?.aborted) return { text: "" };
        return { text: "", error: startError(error) };
      }
      if (signal?.aborted) return { text: "" };
      return await new Promise((resolveTurn) => {
        const abort = () => void stopTurn(run);
        run.finish = (outcome) => {
          if (run.done) return;
          run.done = true;
          signal?.removeEventListener("abort", abort);
          resolveTurn({ text: run.reply(), ...(run.cursor && { cursor: run.cursor }), ...(outcome.error && { error: outcome.error }) });
        };
        run.live = handle;
        signal?.addEventListener("abort", abort, { once: true });
        // Claude Code said its conversation is gone since the query was handed to this turn.
        if (handle.missing && handle.resumed) return run.finish({ error: conversationNotFound });
        claimSession(handle);
        handle.input.push(userMessage(text, images, { uuid: run.uuid, skills: skillsByName(), mentions }));
        if (handle.ended) run.finish({ error: endedError(handle) });
      });
    } finally {
      if (current === run) current = undefined;
    }
  }

  return {
    supportsImages: true,
    skills: skills(),
    get lostSession() { return lost; },
    prepare,
    get contextWindow() { return contextWindow(); },
    // Claude Code takes `/compact` as its command: the worker shows the turn as compacting, which also stops a steer.
    compacts: isCompactionCommand,
    turn,
    async steer({ text, images = [], mentions }) {
      const run = current;
      const handle = run?.live;
      if (!run || run.done || run.stopping || !handle || handle.ended || live !== handle) return false;
      const uuid = randomUUID();
      run.prompts.add(uuid);
      run.steers.set(uuid, text);
      // "now" would cancel the tool calls in flight; "next" waits for them, as T3 Code steers.
      handle.input.push(userMessage(text, images, { uuid, priority: "next", skills: skillsByName(), mentions }));
      return true;
    },
    // T3 Code's stopSubagent: Claude Code stops the one task and reports it as stopped.
    async stopSubagent(nativeId) {
      const handle = live;
      if (!handle || handle.ended || !subagents.stoppable(nativeId)) return false;
      try {
        await within(Promise.resolve().then(() => handle.query.stopTask(nativeId)), interruptTimeout);
        return true;
      } catch {
        return false;
      }
    },
    // T3 Code's Stop on background work: with no turn running, Claude Code's process closes, and its background
    // shells, monitors and subagents with it, and the next message resumes the conversation in a new process.
    // While a turn runs, stop_task ends each background shell and monitor alone, as it ends a subagent, and the
    // turn goes on without them.
    async stopBackgroundWork() {
      if (closed) return false;
      if (current) {
        const handle = live;
        if (!handle || handle.ended) return false;
        let stopped = false;
        for (const id of backgroundTasks.ids()) {
          try {
            await within(Promise.resolve().then(() => handle.query.stopTask(id)), interruptTimeout);
            stopped = true;
          } catch { /* the next shell may still stop */ }
        }
        return stopped;
      }
      if (live && !live.ended) await closeQuery(live);
      return true;
    },
    // T3 Code's ClaudeAdapterV2.forkThread: the thread's session becomes a copy of `session` that ends with the turn
    // whose last message is `cursor`, or with all of it while that turn is still its latest. The next query resumes
    // the copy.
    async fork({ session, cursor, latest }) {
      if (current || closed || (!cursor && !latest)) return false;
      if (live) await closeQuery(live);
      await closing;
      const forked = await sdk.forkSession({ session, cursor, cwd, env });
      if (current || closed || typeof forked !== "string" || !forked) return false;
      sessionID = forked;
      resumable = true;
      unsaved = false;
      lost = false;
      host.saveSession(sessionID);
      return true;
    },
    // A fresh session (/clear, and scheduled tasks that run in one): the next query starts a new Claude Code
    // conversation instead of resuming this one.
    async freshSession() {
      if (current || closed) return;
      if (live) await closeQuery(live);
      await closing;
      sessionID = randomUUID();
      resumable = false;
      unsaved = false;
      lost = false;
      startFailure = undefined;
      host.saveSession(sessionID);
      context.stream = undefined;
      context.compacted = undefined;
      host.contextUsage?.(undefined);
    },
    async close() {
      closed = true;
      if (current) await stopTurn(current);
      if (live) await closeQuery(live);
      await closing;
    },
  };
}

/**
 * Claude Code's install, account and models for Settings › Providers. Starts Claude Code without a prompt, so it
 * never uses model quota.
 */
export async function status({ runtime = {}, cwd } = {}, overrides = {}) {
  const deadline = Date.now() + statusBudget;
  const sdk = { query: sdkQuery, ...overrides };
  let program;
  try {
    program = locate(runtime, cwd, overrides);
  } catch (error) {
    return { installed: false, auth: "unknown", models: modelList(), error: error.message };
  }
  const env = claudeEnvironment(runtime, program.folders);
  const executablePath = program.path;
  const version = (overrides.programVersion ?? programVersion)(executablePath, { env });
  if (!version) {
    return {
      installed: true, executablePath, auth: "unknown", models: modelList(),
      error: "Claude Agent CLI is installed but failed to run.",
    };
  }
  let info;
  try {
    const timeout = Math.max(5_000, Math.min(probeTimeout, deadline - Date.now()));
    info = await probe(sdk, { path: program.path, runtime, env, cwd }, timeout);
  } catch (error) {
    return {
      installed: true, version, executablePath, auth: "unknown", models: modelList(version),
      error: error?.code === "timeout"
        ? `Timed out after ${probeTimeout / 1000}s while checking Claude account status.`
        : "Claude Agent CLI failed while checking account status.",
    };
  }
  const { init, customEndpoint } = info;
  const models = modelList(version, init.models);
  const account = init.account ?? {};
  if (!customEndpoint && authStatus(account) === "unauthenticated") {
    return {
      installed: true, version, executablePath, auth: "unauthenticated", models,
      error: runtime.namedClaude
        ? "Claude could not authenticate. Use this account's sign-in command for a subscription, or check its API credentials."
        : runtime.home
          ? "Claude could not authenticate. For subscription login, run `claude auth login` with CLAUDE_CONFIG_DIR set " +
            `to ${JSON.stringify(claudeHome(env, env.HOME || homedir()))}, then start a new thread. For API-key authentication, ` +
            "check this instance's configured credentials."
          : signedOut,
    };
  }
  // A proxy's token reads as an API key; the endpoint is what it is for.
  const authLabel = account.apiProvider === "bedrock" ? "Amazon Bedrock"
    : customEndpoint ? "Custom API endpoint" : accountLabel(account);
  return {
    installed: true, version, executablePath, auth: "authenticated", supportsLimits: supportsLimits(account, customEndpoint),
    ...(authLabel && { authLabel }),
    ...(typeof account.email === "string" && account.email && { email: account.email }), models,
  };
}

/**
 * Reads the configured Claude Code account's windows from the endpoint Claude Code's /usage reads, with the sign-in
 * Claude Code saved. Asking the endpoint here keeps its answer: a 429's Retry-After holds every later read back (see
 * limits-request.mjs), where Claude Code would forget it with the process. The app reads only accounts whose status
 * supports limits, so API key and cloud provider accounts never get here. Claude Code starts only when the sign-in is
 * missing or the endpoint rejects it, to renew it.
 */
export async function readLimits({ runtime = {}, cwd } = {}, overrides = {}) {
  const readCredential = overrides.readCredential ?? readClaudeCredential;
  try {
    const program = locate(runtime, cwd, overrides);
    const env = claudeEnvironment(runtime, program.folders);
    const { settingEnv } = launchSettings(runtime, env, cwd);
    // Claude Code takes a token from its environment over the saved sign-in.
    const token = settingEnv("CLAUDE_CODE_OAUTH_TOKEN");
    if (!token && settingEnv("CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR")) return { error: "unavailable" };
    const signIn = async () => (token ? { access: token } : readCredential(env));
    // Claude Code renews its saved sign-in as it starts.
    const renew = async () => {
      const { init } = await probe({ query: overrides.query ?? sdkQuery }, { path: program.path, runtime, env, cwd },
        probeTimeout);
      if (authStatus(init.account ?? {}) === "unauthenticated") throw new LimitsError("signed_out");
      return signIn();
    };
    let credential = await signIn();
    const renewed = !credential;
    if (renewed) credential = await renew();
    // Claude Code reads plan limits only with the profile scope; `claude setup-token` leaves it out.
    if (!credential || (credential.scopes && !credential.scopes.includes("user:profile"))) return { error: "unavailable" };
    const read = () => getJSON(claudeUsageEndpoint, {
      authorization: `Bearer ${credential.access}`, "anthropic-beta": "oauth-2025-04-20",
    }, undefined, overrides.limitsRequest);
    let data;
    try {
      data = await read();
    } catch (error) {
      // An expired sign-in, or one another Claude Code has since renewed. A token Claude Code was handed stays as it is.
      if (error?.code !== "sign_in_again" || renewed || token) throw error;
      const rejected = credential.access;
      credential = await renew();
      if (!credential || credential.access === rejected) throw error;
      data = await read();
    }
    const windows = claudeWindows(data);
    if (!windows.length) return { error: "unavailable" };
    const plan = credential.plan;
    return { ...(plan && /^[\w .+-]{1,40}$/.test(plan) && { plan }), windows };
  } catch (error) {
    return limitsFailure(error);
  }
}

/**
 * The instance's settings as a prompt-free start reads them: account selection follows them. Thread-only flags such
 * as --resume or --mcp-config would change the lifecycle of that query. `settingEnv` is a variable as Claude Code
 * sees it, from the --settings env, the shell, then the local, project and user settings.
 */
function launchSettings(runtime, env, cwd) {
  const userHome = env.HOME || homedir();
  const directory = cwd && isDirectory(cwd) ? cwd : userHome;
  const { flags } = parseLaunchArguments(runtime.launchArgs);
  const settings = readLaunchSettings(flags.settings, { cwd: directory, userHome });
  const settingSources = typeof flags["setting-sources"] === "string"
    ? flags["setting-sources"].split(",").map((source) => source.trim()).filter(Boolean) : ["user", "project", "local"];
  const configHome = claudeHome(env, userHome);
  const settingEnv = (name) => settings?.env?.[name] ?? env[name] ??
    (settingSources.includes("local") ? settingsEnv(join(directory, ".claude/settings.local.json"))[name] : undefined) ??
    (settingSources.includes("project") ? settingsEnv(join(directory, ".claude/settings.json"))[name] : undefined) ??
    (settingSources.includes("user") ? settingsEnv(join(configHome, "settings.json"))[name] : undefined);
  return { directory, flags, settings, settingSources, settingEnv };
}

// Starts Claude Code with a prompt that never comes, reads its account and closes it again.
async function probe(sdk, { path, runtime, env, cwd }, timeout) {
  const { directory, flags, settings, settingSources, settingEnv } = launchSettings(runtime, env, cwd);
  const customEndpoint = customEndpointHost(settingEnv("ANTHROPIC_BASE_URL")) !== undefined;
  const abort = new AbortController();
  let exited = Promise.resolve();
  const q = withoutShadowedWarning(() => sdk.query({
    prompt: (async function* () {
      await new Promise((resolveWait) => abort.signal.addEventListener("abort", resolveWait, { once: true }));
    })(),
    options: {
      persistSession: false,
      pathToClaudeCodeExecutable: path,
      abortController: abort,
      settingSources,
      ...(Object.hasOwn(flags, "bare") && { extraArgs: { bare: flags.bare } }),
      // No SessionStart hooks on every check; no MCP servers from settings or claude.ai.
      settings: { ...settings, disableAllHooks: true },
      allowedTools: [],
      mcpServers: {},
      // managed-mcp.json forbids --strict-mcp-config and already leaves the other servers out.
      ...(!existsSync("/Library/Application Support/ClaudeCode/managed-mcp.json") && { strictMcpConfig: true }),
      env: {
        ...env,
        ENABLE_CLAUDEAI_MCP_SERVERS: "false",
        CLAUDE_CODE_AUTO_CONNECT_IDE: "0",
        CLAUDE_CODE_IDE_SKIP_AUTO_INSTALL: "1",
      },
      cwd: directory,
      stderr: () => {},
      spawnClaudeCodeProcess: (spawnOptions) => {
        const child = spawnClaudeCode(spawnOptions);
        exited = child.exited;
        return child;
      },
    },
  }));
  try {
    return await within(q.initializationResult().then((init) => ({ init, customEndpoint })), timeout);
  } finally {
    abort.abort();
    try { q.close(); } catch { /* already closed */ }
    await within(exited, closeTimeout).catch(() => {});
  }
}

function locate(runtime, cwd, overrides) {
  try {
    return (overrides.findAgent ?? findAgent)("claude", {
      binaryPath: runtime.binaryPath, cwd, env: runtime.env, label: "Claude Agent CLI", namedClaude: runtime.namedClaude,
    });
  } catch (error) {
    if (!runtime.namedClaude && error?.code === "not_installed") throw new AgentError("not_installed", notFound);
    throw error;
  }
}

/**
 * The tokens in Claude's context after a model call, from its last model iteration when the usage lists them (T3 Code's
 * claudeProviderTurnTokenUsage): `input` is the whole prompt, cached or not, and `used` adds the reply.
 */
export function claudeContextTokens(usage) {
  const iterations = Array.isArray(usage?.iterations) ? usage.iterations : [];
  const sample = iterations.findLast((iteration) => iteration?.type === "message") ?? usage ?? {};
  const input = (tokenCount(sample.input_tokens) ?? 0) + (tokenCount(sample.cache_creation_input_tokens) ?? 0) +
    (tokenCount(sample.cache_read_input_tokens) ?? 0);
  return { input, used: input + (tokenCount(sample.output_tokens) ?? 0) };
}

/** T3 Code's mergeClaudeStreamUsage: message_delta's counts replace the ones message_start gave. */
function mergeStreamUsage(current, delta) {
  const pick = (key, fallback) => tokenCount(delta[key]) ?? tokenCount(current[key]) ?? fallback;
  return {
    ...current,
    iterations: delta.iterations ?? current.iterations,
    input_tokens: pick("input_tokens", 0),
    cache_creation_input_tokens: pick("cache_creation_input_tokens", null),
    cache_read_input_tokens: pick("cache_read_input_tokens", null),
    output_tokens: pick("output_tokens", 0),
  };
}

/**
 * The settings Claude Code gets over --settings: the launch argument's, the selection's Fast Mode, Ultracode and
 * Thinking, and the instance's Auto-compact after as `autoCompactWindow` and CLAUDE_CODE_AUTO_COMPACT_WINDOW, as T3
 * Code's makeClaudeQueryOptions sends them. Undefined when there is nothing to send.
 */
export function claudeQuerySettings(launchSettings, selectionSettings = {}, autoCompactWindow) {
  const settings = Object.keys(selectionSettings).length ? { ...launchSettings, ...selectionSettings } : launchSettings;
  if (!autoCompactSettingPattern.test(autoCompactWindow ?? "")) return settings;
  return {
    ...settings,
    autoCompactWindow: Number(autoCompactWindow),
    env: { ...settings?.env, CLAUDE_CODE_AUTO_COMPACT_WINDOW: autoCompactWindow },
  };
}

/**
 * T3 Code's claudeLocalSettingsDirectory: where Claude Code reads settings.local.json, the main checkout of the
 * repository holding `cwd` (a worktree's main checkout), unless that is the home folder; `cwd` outside a repository.
 */
export function claudeLocalSettingsDirectory(cwd, userHome) {
  for (let directory = resolve(cwd); ; directory = dirname(directory)) {
    if (existsSync(join(directory, ".git"))) {
      const root = mainCheckoutRoot(directory);
      return root === userHome ? cwd : root;
    }
    if (dirname(directory) === directory) return cwd;
  }
}

function mainCheckoutRoot(checkout) {
  let pointer;
  try {
    pointer = readFileSync(join(checkout, ".git"), "utf8");
  } catch {
    return checkout;
  }
  const gitDirectory = /^gitdir:\s*(.+)$/m.exec(pointer)?.[1]?.trim();
  if (gitDirectory === undefined) return checkout;
  const worktreeGitDirectory = resolve(checkout, gitDirectory);
  try {
    const common = resolve(worktreeGitDirectory, readFileSync(join(worktreeGitDirectory, "commondir"), "utf8").trim());
    return basename(common) === ".git" ? dirname(common) : checkout;
  } catch {
    return checkout;
  }
}

/**
 * The auto-compact window Claude Code is set to, as T3 Code's resolveAutoCompactWindow finds it: nothing when
 * DISABLE_COMPACT, DISABLE_AUTO_COMPACT or `autoCompactEnabled: false` turn compaction off, else the instance's
 * Auto-compact after (`setting`), then CLAUDE_CODE_AUTO_COMPACT_WINDOW, then the model's `modelSettings` entry (where
 * "auto" means Claude's own choice, which is not known) or `autoCompactWindow`, from the --settings launch argument
 * first and then the settings files: the local settings in the main checkout and in `cwd`, the project's, then the
 * user's. Only windows from 100,000 to 1,000,000 count. Without one, Claude Code decides alone and the threshold is
 * unknown.
 */
export function claudeAutoCompactWindow({ cwd, home, userHome = homedir(), launchSettings, env = {}, model, setting }) {
  const read = (path) => {
    try {
      const value = JSON.parse(readFileSync(path, "utf8"));
      return value && typeof value === "object" && !Array.isArray(value) ? value : {};
    } catch {
      return {};
    }
  };
  const local = cwd ? claudeLocalSettingsDirectory(cwd, userHome) : undefined;
  const files = [
    ...(cwd ? [
      join(local, ".claude", "settings.local.json"),
      ...(local === cwd ? [] : [join(cwd, ".claude", "settings.local.json")]),
      join(cwd, ".claude", "settings.json"),
    ] : []),
    ...(home ? [join(home, "settings.json")] : []),
  ];
  const sources = [launchSettings ?? {}, ...files.map(read)];
  const variable = (name) => {
    for (const source of sources) {
      if (typeof source.env?.[name] === "string") return source.env[name];
    }
    return env[name];
  };
  const truthy = (value) => typeof value === "string" && ["1", "true", "yes", "on"].includes(value.trim().toLowerCase());
  if (truthy(variable("DISABLE_COMPACT")) || truthy(variable("DISABLE_AUTO_COMPACT"))) return undefined;
  if (sources.map((source) => source.autoCompactEnabled).find((value) => typeof value === "boolean") === false) return undefined;
  if (autoCompactSettingPattern.test(setting ?? "")) return Number(setting);
  const valid = (value) => (Number.isInteger(value) && value >= 100_000 && value <= 1_000_000 ? value : undefined);
  const fromEnvironment = variable("CLAUDE_CODE_AUTO_COMPACT_WINDOW");
  const environmentWindow = fromEnvironment === undefined ? undefined : valid(Number(fromEnvironment));
  if (environmentWindow) return environmentWindow;
  const modelID = String(model ?? "").replace(/\[1m\]$/i, "");
  for (const source of sources) {
    const models = source.modelSettings;
    const modelWindow = models && typeof models === "object" ? models[modelID]?.autoCompactWindow : undefined;
    if (modelWindow === "auto") return undefined;
    const window = valid(modelWindow) ?? valid(source.autoCompactWindow);
    if (window) return window;
  }
  return undefined;
}

/** Where Claude Code compacts on its own: its window less the reserve, when that window is below the model's. */
export function claudeAutoCompactThreshold(window, maxTokens) {
  return window > 0 && (maxTokens === undefined || window < maxTokens) ? window - autoCompactReserve : undefined;
}

function claudeHome(env, userHome) {
  const configDir = env.CLAUDE_CONFIG_DIR?.trim();
  return configDir ? resolve(configDir) : join(userHome, ".claude");
}

function expandHome(path, userHome) {
  const value = path.trim();
  return resolve(value === "~" ? userHome : value.startsWith("~/") ? join(userHome, value.slice(2)) : value);
}

/**
 * Launch arguments as T3 Code reads them: `--flag value`, `--flag=value` or a bare `--flag`. --add-dir and --plugin-dir
 * repeat; the rest go to Claude Code as they are.
 */
export function parseLaunchArguments(text) {
  const tokens = launchArguments(text);
  const flags = {};
  const directories = [];
  const plugins = [];
  for (let index = 0; index < tokens.length; index += 1) {
    const token = tokens[index];
    if (token === "--") break;
    if (!token.startsWith("--")) continue;
    let name = token.slice(2);
    let value = null;
    const equals = name.indexOf("=");
    if (equals !== -1) {
      value = name.slice(equals + 1);
      name = name.slice(0, equals);
    } else if (name === "add-dir") {
      // --add-dir takes every folder up to the next flag.
      while (tokens[index + 1] !== undefined && !tokens[index + 1].startsWith("--")) directories.push(tokens[++index]);
      continue;
    } else {
      const next = tokens[index + 1];
      // Claude takes the next token as --append-system-prompt's text even when it starts with `--`.
      if (next !== undefined && (name === "append-system-prompt" || !next.startsWith("--"))) {
        value = next;
        index += 1;
      }
    }
    if (name === "add-dir") {
      if (value !== null) directories.push(value);
    } else if (name === "plugin-dir") {
      if (value !== null) plugins.push(value);
    } else {
      flags[name] = value;
    }
  }
  return { flags, directories, plugins };
}

/** A folder or file named in the Launch arguments: `~` is the home folder, and a relative path is the thread's folder's. */
function launchPath(path, { cwd, userHome }) {
  const value = path.trim();
  return value === "~" || value.startsWith("~/") ? expandHome(value, userHome) : resolve(cwd ?? userHome, value);
}

function readLaunchSettings(settingsArg, { cwd, userHome }) {
  let settings;
  if (typeof settingsArg === "string") {
    const inline = settingsArg.trim().startsWith("{");
    const path = inline ? undefined : launchPath(settingsArg, { cwd, userHome });
    try {
      settings = JSON.parse(inline ? settingsArg : readFileSync(path, "utf8"));
    } catch {
      settings = undefined;
    }
    if (!settings || typeof settings !== "object" || Array.isArray(settings)) {
      throw new AgentError("invalid_arguments", "Claude could not read the --settings launch argument" +
        `${path ? ` at ${path}` : ""} as a JSON object. Fix it in the Claude launch arguments, then send the message ` +
        "again.");
    }
  }
  return settings;
}

// The launch arguments that become SDK options: Claude Code would otherwise lose them to the SDK's own.
function readLaunchSetup(launch, { cwd, userHome }) {
  const {
    "permission-mode": _mode, "dangerously-skip-permissions": _skip, "append-system-prompt": appendText,
    "append-system-prompt-file": appendFile, settings: settingsArg, ...extraArgs
  } = launch.flags;
  const filePath = (path) => launchPath(path, { cwd, userHome });
  const settings = readLaunchSettings(settingsArg, { cwd, userHome });
  const append = [];
  if (typeof appendFile === "string") {
    const path = filePath(appendFile);
    try {
      append.push(readFileSync(path, "utf8").replace(/\r?\n$/, ""));
    } catch {
      throw new AgentError("invalid_arguments", "Claude could not read the --append-system-prompt-file launch argument " +
        `at ${path}. Fix the path in the Claude launch arguments, then send the message again.`);
    }
  }
  if (typeof appendText === "string") append.push(appendText);
  return {
    settings,
    append: append.filter(Boolean).join("\n\n") || undefined,
    extraArgs,
    directories: launch.directories.map(filePath),
    plugins: launch.plugins.map(filePath),
  };
}

// Whether Claude's settings forbid bypass permissions (and auto mode), from every place Claude Code reads them.
async function bypassAvailability({ cwd, home, customHome, launchSettings, sdk }) {
  const read = (path) => {
    try {
      const value = JSON.parse(readFileSync(path, "utf8"));
      return value && typeof value === "object" ? value : {};
    } catch {
      return {};
    }
  };
  // The SDK reads user settings from the default folder; a custom one is read here.
  const resolved = await sdk.resolveSettings({
    ...(cwd && { cwd }), settingSources: customHome ? ["project", "local"] : ["user", "project", "local"],
  });
  const sources = [resolved?.effective, customHome ? read(join(home, "settings.json")) : {},
    read(join(home, "remote-settings.json")), launchSettings ?? {}];
  return {
    bypassDisabled: sources.some((source) => source?.permissions?.disableBypassPermissionsMode === "disable"),
    autoDisabled: sources.some((source) => source?.disableAutoMode === "disable" ||
      source?.permissions?.disableAutoMode === "disable"),
  };
}

/**
 * A user message for Claude Code: images first, then the text, as T3 Code sends them. With `skills` (by name), a `$name`
 * the user typed in `mentions` runs that skill as `/name` (planClaudeSkillDispatch).
 */
export function userMessage(text, images = [], { uuid, priority, skills, mentions } = {}) {
  const dispatch = skills ? planClaudeSkillDispatch(text, skills, mentions) : undefined;
  const texts = dispatch ? [dispatch.leadingText, dispatch.commandText].filter(Boolean) : text ? [text] : [];
  const content = images.length || dispatch
    ? [
      ...images.map(({ mimeType, data }) => ({ type: "image", source: { type: "base64", media_type: mimeType, data } })),
      ...texts.map((value) => ({ type: "text", text: value })),
    ]
    : text;
  return {
    type: "user", message: { role: "user", content }, parent_tool_use_id: null,
    ...(uuid && { uuid }), ...(priority && { priority }),
  };
}

// Claude's AskUserQuestion input as tncode's question card, keyed by the question text for the answer.
function claudeQuestions(input) {
  const list = Array.isArray(input?.questions) ? input.questions : [];
  return list.flatMap((value, index) => {
    const prompt = typeof value?.question === "string" ? value.question.trim() : "";
    if (!prompt) return [];
    const header = typeof value.header === "string" && value.header.trim()
      ? value.header.trim() : `Question ${index + 1}`;
    const options = (Array.isArray(value.options) ? value.options : []).flatMap((option) => {
      const label = typeof option?.label === "string" ? option.label.trim() : "";
      if (!label) return [];
      const description = typeof option.description === "string" ? option.description.trim() : "";
      return [{ label, ...(description && { description }) }];
    });
    return [{ key: prompt, question: { header, prompt, options, multiSelect: value.multiSelect === true } }];
  });
}

function approvalDetails(toolName, input, description) {
  const value = (key) => (typeof input?.[key] === "string" && input[key].trim() ? input[key] : undefined);
  const known = value("command") ?? value("file_path") ?? value("notebook_path") ?? value("path") ?? value("url") ??
    value("query") ?? value("pattern");
  if (known) return known;
  if (typeof description === "string" && description.trim()) return description.trim();
  const serialized = JSON.stringify(input ?? {}, null, 2);
  return serialized.length <= 4000 ? serialized : serialized.slice(0, 3997) + "...";
}

/** A short line for the turn's activity: the command, file, query or MCP tool Claude is using. */
export function activityLabel(name, input = {}) {
  const tool = typeof name === "string" && name ? name : "tool";
  const mcp = /^mcp__(.+?)__(.+)$/.exec(tool);
  if (mcp) return `${mcp[1]}/${mcp[2]}`;
  const value = (key) => (typeof input?.[key] === "string" && input[key].trim() ? input[key].trim() : undefined);
  const detail = tool === "Bash" ? value("command")
    : ["Read", "Edit", "Write", "MultiEdit", "NotebookEdit"].includes(tool) ? value("file_path") ?? value("notebook_path")
      : tool === "WebSearch" ? value("query")
        : tool === "WebFetch" ? value("url")
          : ["Glob", "Grep"].includes(tool) ? value("pattern")
            : ["Agent", "Task"].includes(tool) ? value("description")
              : undefined;
  const line = (detail ?? tool).split("\n", 1)[0];
  return line.length > 200 ? line.slice(0, 199) + "…" : line;
}

function echoedPrompts(message) {
  if (Array.isArray(message.user_message_uuids)) {
    return message.user_message_uuids.filter((uuid) => typeof uuid === "string");
  }
  return typeof message.user_message_uuid === "string" ? [message.user_message_uuid] : [];
}

const contextWindowFull =
  "Claude stopped: the prompt exceeds the model's context window. Run /compact or start a new thread.";

function terminalError(reason, hint) {
  switch (reason) {
    case "api_error": return hint ?? "Claude gave up after repeated API errors.";
    case "malformed_tool_use_exhausted": return "Claude gave up after repeated malformed tool calls.";
    case "budget_exhausted": return "Claude stopped: the turn's token budget was exhausted.";
    case "structured_output_retry_exhausted": return "Claude could not produce the requested structured output.";
    case "tool_deferred_unavailable":
      return "Claude could not resume a deferred tool call: the tool is no longer available.";
    case "turn_setup_failed": return "Claude could not start the turn.";
    case "blocking_limit": return hint ?? contextWindowFull;
    case "rapid_refill_breaker": return "Claude stopped: the context refilled too quickly after compaction.";
    case "prompt_too_long": return contextWindowFull;
    case "image_error": return "Claude stopped: an image in the conversation could not be processed.";
    case "model_error": return "Claude stopped: the model returned an error.";
    default: return undefined;
  }
}

/** The error a turn's result reports, in T3 Code's words, or undefined when it succeeded. */
export function resultError(message, hint) {
  const listed = (Array.isArray(message.errors) ? message.errors : [])
    .find((error) => typeof error === "string" && !error.startsWith("[ede_diagnostic]"));
  const result = typeof message.result === "string" ? message.result : "";
  const apiError = message.subtype === "success" && message.terminal_reason === "api_error" &&
    result.trim().startsWith("API Error:") ? result.slice(0, 500) : undefined;
  const structured = message.subtype === "success" && message.api_error_status === 529
    ? "Claude API is overloaded (529). Try again shortly."
    : message.subtype === "success" && message.api_error_status === 429
      ? "Claude API rate limit reached. Try again later."
      : terminalError(message.terminal_reason, hint ?? apiError);
  if (message.subtype !== "success") {
    return listed ?? structured ?? (message.errors?.join("\n") || "Claude could not complete the request.");
  }
  if (!message.is_error && structured === undefined) return undefined;
  return listed ?? structured ?? hint ?? (result || "Claude could not complete the request.");
}

function startError(error) {
  if (error instanceof AgentError && error.code !== "timeout" && error.code !== "aborted") return error.message;
  if (error?.code === "timeout") return error.message || "Claude Code did not start in time.";
  const reported = /^Claude Code returned an error result: ([\s\S]+)$/.exec(error?.message ?? "")?.[1];
  if (reported) return `Claude Code could not start: ${reported.trim().slice(0, 500)}`;
  const line = error?.handle?.stderr.trim().split("\n").at(-1)?.trim();
  return line
    ? `Claude Code could not start: ${stripVTControlCharacters(line).slice(0, 300)}` : "Claude Code could not start.";
}

function endedError(handle) {
  if (handle.missing && handle.resumed) return conversationNotFound;
  if (!handle.answered) return startError(Object.assign(handle.error ?? {}, { handle }));
  return "Claude Code stopped before the turn finished.";
}

// T3 Code's reading of Claude's account: only tokenSource "none" with no key, email or plan means signed out.
function authStatus(account) {
  if (account.apiProvider !== undefined && account.apiProvider !== "firstParty") return "authenticated";
  if (account.tokenSource !== "none") return "authenticated";
  return hasApiKey(account.apiKeySource) || account.email || account.subscriptionType
    ? "authenticated" : "unauthenticated";
}

function hasApiKey(source) {
  return Boolean(source) && source !== "none";
}

function supportsLimits(account, customEndpoint) {
  if (customEndpoint || hasApiKey(account.apiKeySource) ||
      (account.apiProvider !== undefined && account.apiProvider !== "firstParty")) return false;
  if (account.tokenSource === "claude.ai") return true;
  return typeof account.subscriptionType === "string" && Boolean(account.subscriptionType.trim()) &&
    [undefined, "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR"].includes(account.tokenSource);
}

function titleCase(value) {
  return value.split(/[\s_-]+/g).filter(Boolean)
    .map((part) => part[0].toUpperCase() + part.slice(1).toLowerCase()).join(" ");
}

function subscriptionLabel(type) {
  const plans = {
    claudemaxsubscription: "Max", claudemax5xsubscription: "Max", claudemax20xsubscription: "Ultra",
    claudeenterprisesubscription: "Enterprise", claudeteamsubscription: "Team", claudeprosubscription: "Pro",
    claudefreesubscription: "Free", max: "Max", maxplan: "Max", max5: "Max", max20: "Ultra", enterprise: "Enterprise",
    team: "Team", pro: "Pro", free: "Free",
  };
  return plans[type.toLowerCase().replace(/[\s_-]+/g, "")] ?? titleCase(type);
}

function accountLabel(account) {
  const method = account.tokenSource?.toLowerCase().replace(/[\s_-]+/g, "");
  if (["apikey", "anthropicapikey", "anthropicauthtoken"].includes(method) || hasApiKey(account.apiKeySource)) {
    return "Claude API Key";
  }
  if (typeof account.subscriptionType !== "string" || !account.subscriptionType) return undefined;
  const label = subscriptionLabel(account.subscriptionType);
  const normalized = label.toLowerCase().replace(/[\s_-]+/g, "");
  if (normalized.startsWith("claude") && normalized.endsWith("subscription")) return label;
  if (normalized.startsWith("claude")) return `${label} Subscription`;
  if (normalized.endsWith("subscription")) return `Claude ${label}`;
  return `Claude ${label} Subscription`;
}

function customEndpointHost(baseURL) {
  const endpoint = URL.parse(baseURL?.trim() ?? "");
  return endpoint && ["http:", "https:"].includes(endpoint.protocol) && endpoint.hostname &&
    endpoint.hostname !== "api.anthropic.com" ? endpoint.hostname : undefined;
}

function settingsEnv(path) {
  try {
    const env = JSON.parse(readFileSync(path, "utf8"))?.env;
    return env && typeof env === "object" ? env : {};
  } catch {
    return {};
  }
}


function isDirectory(path) {
  try { return statSync(path).isDirectory(); } catch { return false; }
}

/**
 * Starts Claude Code in its own process group, as T3 Code does, so whatever it leaves running ends with it, also when
 * tncode quits. `exited` settles once it is gone.
 */
export function spawnClaudeCode({ command, args, cwd, env, signal }, onStderr = () => {}) {
  const child = spawn(command, args, { cwd, env, signal, detached: true, stdio: ["pipe", "pipe", "pipe"] });
  // Always drained, so a chatty CLI never blocks on a full pipe.
  child.stderr.setEncoding("utf8").on("data", onStderr);
  const killGroup = () => {
    if (!child.pid) return;
    try { process.kill(-child.pid, "SIGKILL"); } catch { /* the group has exited */ }
  };
  process.once("exit", killGroup);
  child.exited = new Promise((resolveExit) => {
    const done = () => {
      killGroup();
      process.removeListener("exit", killGroup);
      resolveExit();
    };
    child.once("exit", done);
    child.once("error", () => { if (child.exitCode === null && child.signalCode === null && !child.pid) done(); });
  });
  return child;
}

// query() warns when canUseTool meets bypass permissions or allowedTools; tncode passes both on purpose, as T3 Code does.
function withoutShadowedWarning(run) {
  const emitWarning = process.emitWarning;
  process.emitWarning = function (warning, ...rest) {
    if (typeof rest[0] === "object" && rest[0]?.code === "CLAUDE_SDK_CAN_USE_TOOL_SHADOWED") return;
    return Reflect.apply(emitWarning, this, [warning, ...rest]);
  };
  try {
    return run();
  } finally {
    process.emitWarning = emitWarning;
  }
}

// The user messages a query reads, as an async iterable that waits for the next one until it is closed.
function inputQueue() {
  const items = [];
  let wake;
  let closed = false;
  return {
    push(message) {
      if (closed) return;
      items.push(message);
      wake?.();
    },
    close() {
      closed = true;
      wake?.();
    },
    async *[Symbol.asyncIterator]() {
      while (true) {
        if (items.length) {
          yield items.shift();
          continue;
        }
        if (closed) return;
        await new Promise((resolveWake) => { wake = resolveWake; });
        wake = undefined;
      }
    },
  };
}

// tncode shows one card at a time, and Claude can ask about parallel tool calls together.
function oneAtATime() {
  let last = Promise.resolve();
  return (show) => {
    const next = last.then(show, show);
    last = next.catch(() => {});
    return next;
  };
}

function within(promise, ms, signal, message = "Claude Code did not answer in time.") {
  return new Promise((resolveValue, reject) => {
    if (signal?.aborted) return reject(new AgentError("aborted", "Stopped."));
    const timer = setTimeout(() => reject(new AgentError("timeout", message)), ms);
    const abort = () => reject(new AgentError("aborted", "Stopped."));
    signal?.addEventListener("abort", abort, { once: true });
    Promise.resolve(promise).then(resolveValue, reject).finally(() => {
      clearTimeout(timer);
      signal?.removeEventListener("abort", abort);
    });
  });
}

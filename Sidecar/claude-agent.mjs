import { spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { existsSync, readFileSync, statSync } from "node:fs";
import { homedir } from "node:os";
import { join, resolve } from "node:path";
import { stripVTControlCharacters } from "node:util";
import { query as sdkQuery, resolveSettings as sdkResolveSettings } from "@anthropic-ai/claude-agent-sdk";
import { AgentError, agentEnvironment, findAgent, launchArguments, programVersion } from "./agent-exec.mjs";
import { discoverClaudeSkills, planClaudeSkillDispatch, userInvocableSkills } from "./claude-skills.mjs";
import { claudeWindows } from "./limit-windows.mjs";

// Claude through the user's own Claude Code, driven with the Claude Agent SDK the way T3 Code's Claude provider is
// (ClaudeAdapterV2.ts for threads, ClaudeProvider.ts for status). The SDK always gets the user's `claude`; the copy of
// Claude Code it bundles is never installed into the app.

const notFound = "Claude Agent CLI (`claude`) was not found on PATH.";
const signedOut = "Claude Code is not authenticated. Run `claude auth login` and try again.";
const missingConversation = "No conversation found with session ID:";
const permissionModes = {
  supervised: "default", autoAcceptEdits: "acceptEdits", auto: "auto", fullAccess: "bypassPermissions",
};
const claudeEfforts = ["low", "medium", "high", "xhigh", "max"];
// The SDK leaves start-up unbounded; on a loaded machine it takes about a minute.
const bootTimeout = 5 * 60_000;
const mcpTimeout = 90_000;
const interruptTimeout = 10_000;
const closeTimeout = 5_000;
const statusBudget = 28_000;
const probeTimeout = 25_000;
// request_secret waits up to an hour for the user; Claude's own MCP tool timeout is 60 s.
const mcpToolTimeout = 65 * 60_000;

// T3 Code's Claude models (model-manifest.json, providers.claudeAgent) in its order, with the Claude Code version each
// needs. Efforts drop T3's ultracode and ultrathink, which are not efforts here.
const fullEfforts = claudeEfforts;
const noXhigh = ["low", "medium", "high", "max"];
const catalog = [
  ["claude-opus-5-5", "Claude Opus 5.5", "2.1.280", fullEfforts, "medium", ["opus", "opus-5.5", "claude-opus-5.5"]],
  ["claude-sonnet-5-5", "Claude Sonnet 5.5", "2.1.284", fullEfforts, "high",
    ["sonnet", "sonnet-5.5", "claude-sonnet-5.5"]],
  ["claude-fable-5-2", "Claude Fable 5.2", "2.1.321", fullEfforts, "medium", ["fable", "fable-5.2", "claude-fable-5.2"]],
  ["claude-fable-5-1", "Claude Fable 5.1", "2.1.257", fullEfforts, "medium", ["fable-5.1", "claude-fable-5.1"], true],
  ["claude-fable-5", "Claude Fable 5", "2.1.169", fullEfforts, "medium", [], true],
  ["claude-opus-5", "Claude Opus 5", "2.1.219", fullEfforts, "high",
    ["opus-5", "claude-opus-5.0", "claude-opus-5-0"], true],
  ["claude-opus-4-8", "Claude Opus 4.8", "2.1.154", fullEfforts, "high", ["opus-4.8", "claude-opus-4.8"], true],
  ["claude-opus-4-7", "Claude Opus 4.7", "2.1.111", fullEfforts, "xhigh", ["opus-4.7", "claude-opus-4.7"], true],
  ["claude-opus-4-6", "Claude Opus 4.6", undefined, noXhigh, "high",
    ["opus-4.6", "claude-opus-4.6", "claude-opus-4-6-20251117"], true],
  ["claude-opus-4-5", "Claude Opus 4.5", undefined, noXhigh, "high", [], true],
  ["claude-sonnet-5", "Claude Sonnet 5", undefined, fullEfforts, "high",
    ["sonnet-5", "claude-sonnet-5.0", "claude-sonnet-5-0"], true],
  ["claude-sonnet-4-6", "Claude Sonnet 4.6", undefined, noXhigh, "high",
    ["sonnet-4.6", "claude-sonnet-4.6", "claude-sonnet-4-6-20251117"], true],
  ["claude-haiku-5-5", "Claude Haiku 5.5", "2.1.293", fullEfforts, "medium", ["haiku", "haiku-5.5", "claude-haiku-5.5"]],
  ["claude-haiku-4-5", "Claude Haiku 4.5", undefined, undefined, undefined,
    ["haiku-4.5", "claude-haiku-4.5", "claude-haiku-4-5-20251001"], true],
].map(([id, name, minVersion, efforts, defaultEffort, aliases, legacy]) =>
  ({ id, name, minVersion, efforts, defaultEffort, aliases, legacy: legacy === true }));
const defaultModel = "claude-opus-5-5";

/**
 * Opens a thread on Claude Code (see agent-worker.mjs for the AgentSession contract). `overrides` replaces the SDK's
 * `query` and `resolveSettings`, `findAgent` and `programVersion` in tests; the app never passes it.
 */
export async function open(options, overrides = {}) {
  const { cwd, model, effort, permission, mcp, host } = options;
  const runtime = options.runtime ?? {};
  const sdk = { query: sdkQuery, resolveSettings: sdkResolveSettings, ...overrides };
  const program = locate(runtime, cwd, overrides);
  const launch = parseLaunchArguments(runtime.launchArgs);
  const env = claudeEnvironment(runtime, program.folders);
  const userHome = runtime.env?.HOME || homedir();
  const configHome = claudeHome(runtime, userHome);

  let sessionID = options.session ?? randomUUID();
  // Whether Claude Code may already hold the conversation, so the next query resumes it.
  let resumable = Boolean(options.session);
  if (!options.session) host.saveSession(sessionID);
  let setup;
  let policy;
  let announcedDowngrade = false;
  let live;
  let closing = Promise.resolve();
  let current;
  let closed = false;
  const askHost = oneAtATime();

  function launchSetup() {
    setup ??= readLaunchSetup(launch, { cwd, userHome });
    return setup;
  }

  // The skills Claude Code loads here, read again for each message as T3 Code does, so a new one works at once.
  function skills() {
    try {
      return discoverClaudeSkills({
        cwd, home: runtime.home, env: runtime.env ?? process.env, userHome,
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

  // Only Auto lets Claude's own review decide; any other ask that reaches tncode needs the user. That includes Full
  // access, where Claude still asks when an ask rule or a safety check stops bypass.
  function requiresApproval(turn) {
    const liveMode = turn?.live?.mode;
    return policy.downgraded || policy.mode !== "auto" || (liveMode !== undefined && liveMode !== "auto");
  }

  async function canUseTool(toolName, input, { signal, toolUseID, decisionReason, matchedAskRule, title, description }) {
    const turn = current;
    const cancelled = { behavior: "deny", message: "User cancelled tool execution.", interrupt: true, toolUseID };
    if (!turn || turn.done || !turn.live) {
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
    if (!requiresApproval(turn)) return { behavior: "allow", updatedInput: input, toolUseID };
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

  function startQuery({ resume }) {
    const { settings, append, extraArgs, directories, plugins } = launchSetup();
    const input = inputQueue();
    const handle = { input, ended: false, answered: false, missing: false, stderr: "", exited: Promise.resolve() };
    const queryOptions = {
      cwd,
      model,
      ...(claudeEfforts.includes(effort) && { effort }),
      permissionMode: policy.mode,
      ...(policy.mode === "bypassPermissions" && { allowDangerouslySkipPermissions: true }),
      // Always installed, as T3 Code does: AskUserQuestion and Claude's own ask rules come through it in every mode.
      canUseTool,
      includePartialMessages: true,
      promptSuggestions: false,
      pathToClaudeCodeExecutable: program.path,
      env,
      systemPrompt: { type: "preset", preset: "claude_code", ...(append && { append }) },
      tools: { type: "preset", preset: "claude_code" },
      settingSources: ["user", "project", "local"],
      ...(mcp && { allowedTools: [`mcp__${mcp.name}__*`] }),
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
            message.errors?.some((error) => String(error).startsWith(missingConversation))) handle.missing = true;
        if (current?.live === handle) receive(current, message);
      }
    } catch (error) {
      handle.error = error;
    } finally {
      handle.ended = true;
      handle.input.close();
      if (handle.stderr.includes(missingConversation)) handle.missing = true;
      if (live === handle) live = undefined;
      if (current?.live === handle && !current.stopping) current.finish({ error: endedError(handle) });
    }
  }

  // Sends the bearer token over the CLI's stdin once it is up, as T3 Code does, so it stays out of argv and env.
  async function ready(handle, signal) {
    // A Claude Code that exits while starting fails at once instead of at the start-up deadline.
    const exited = handle.done.then(() => Promise.reject(handle.error ?? new Error("Claude Code exited.")));
    await within(Promise.race([handle.query.initializationResult(), exited]), bootTimeout, signal,
      "Claude Code did not start in time.");
    if (!mcp) return;
    const server = { type: mcp.type ?? "http", url: mcp.url, headers: mcp.headers, timeout: mcpToolTimeout };
    try {
      await within(handle.query.setMcpServers({ [mcp.name]: server }), mcpTimeout, signal);
    } catch (error) {
      // Claude carries on without tncode's tools, as T3 Code's does.
      if (signal?.aborted) throw error;
    }
  }

  async function ensureQuery(signal) {
    await closing;
    if (live && !live.ended) return live;
    await permissionPolicy();
    let handle = startQuery({ resume: resumable });
    try {
      await ready(handle, signal);
    } catch (error) {
      await closeQuery(handle);
      if (!resumable || !handle.missing || signal?.aborted) throw Object.assign(error, { handle });
      // Claude Code no longer has the conversation, so the thread goes on in a new one.
      if (options.session) {
        host.notice("warning", "Claude could not find this thread’s earlier conversation, so it started a new one.");
      }
      sessionID = randomUUID();
      host.saveSession(sessionID);
      handle = startQuery({ resume: false });
      try {
        await ready(handle, signal);
      } catch (retryError) {
        await closeQuery(handle);
        throw Object.assign(retryError, { handle });
      }
    }
    resumable = true;
    if (closed) {
      await closeQuery(handle);
      throw new AgentError("aborted", "Stopped.");
    }
    live = handle;
    return handle;
  }

  function closeQuery(handle) {
    if (live === handle) live = undefined;
    handle.input.close();
    try { handle.query.close(); } catch { /* already closed */ }
    const done = Promise.all([handle.done, handle.exited]);
    closing = within(done, closeTimeout).catch(() => {});
    return closing;
  }

  function receive(turn, message) {
    if (!message || typeof message !== "object" || turn.done || turn.stopping) return;
    const echoed = echoedPrompts(message);
    acceptSteers(turn, message, echoed);
    // Output Claude started for another prompt, such as a finished background task, is not this turn's.
    if (echoed.length && !echoed.some((uuid) => turn.prompts.has(uuid))) return;
    if (message.type === "stream_event" && !message.parent_tool_use_id) streamEvent(turn, message.event);
    else if (message.type === "assistant" && !message.parent_tool_use_id) assistantMessage(turn, message);
    else if (message.type === "system" && message.subtype === "api_retry" && !turn.retried) {
      turn.retried = true;
      const name = String(message.error ?? "error").replaceAll("_", " ");
      host.notice("warning", `Claude API ${name}. Retrying (attempt ${message.attempt} of ${message.max_retries}).`);
    } else if (message.type === "result") {
      if (!echoed.length && message.origin?.kind === "task-notification") return;
      const error = resultError(message, turn.failureHint);
      turn.result = message;
      // Claude answers a steer it has not read yet as its next turn, whose result then ends this one.
      if (!error && turn.steers.size && echoed.length) {
        turn.held = message;
        return;
      }
      turn.finish(error ? { error } : {});
    }
  }

  function acceptSteers(turn, message, echoed) {
    if (!turn.steers.size) return;
    const lifecycle = message.type === "command_lifecycle" && typeof message.command_uuid === "string"
      ? { uuid: message.command_uuid, state: message.state } : undefined;
    const accepted = lifecycle ? (lifecycle.state === "started" ? [lifecycle.uuid] : []) : echoed;
    for (const uuid of accepted) {
      if (turn.steers.delete(uuid)) turn.held = undefined;
    }
    if (lifecycle && ["cancelled", "discarded", "refused"].includes(lifecycle.state) && turn.steers.has(lifecycle.uuid)) {
      const text = turn.steers.get(lifecycle.uuid);
      turn.steers.delete(lifecycle.uuid);
      host.notice("warning", `Claude did not read your steer. Resend it if needed: "${text}"`);
      if (!turn.steers.size && turn.held) turn.finish({});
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
    const run = {
      uuid: randomUUID(), prompts: new Set(), steers: new Map(), segments: [], blocks: new Map(), streamed: new Set(),
      onActivity, done: false, stopping: false, retried: false,
    };
    run.prompts.add(run.uuid);
    let lastText = "";
    run.reply = () => {
      const reply = run.segments.filter((segment) => segment.trim()).join("\n\n");
      if (reply || run.result?.subtype !== "success" || run.result.is_error) return reply;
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
        handle = await ensureQuery(signal);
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
          resolveTurn({ text: run.reply(), ...(outcome.error && { error: outcome.error }) });
        };
        run.live = handle;
        signal?.addEventListener("abort", abort, { once: true });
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
  const version = (overrides.programVersion ?? programVersion)(program.path, { env });
  if (!version) {
    return {
      installed: true, auth: "unknown", models: modelList(), error: "Claude Agent CLI is installed but failed to run.",
    };
  }
  const userHome = runtime.env?.HOME || homedir();
  let info;
  try {
    const timeout = Math.max(5_000, Math.min(probeTimeout, deadline - Date.now()));
    info = await probe(sdk, { path: program.path, runtime, env, cwd }, timeout);
  } catch (error) {
    return {
      installed: true, version, auth: "unknown", models: modelList(version),
      error: error?.code === "timeout"
        ? `Timed out after ${probeTimeout / 1000}s while checking Claude account status.`
        : "Claude Agent CLI failed while checking account status.",
    };
  }
  const { init, customEndpoint } = info;
  const models = modelList(version, init.models);
  const account = init.account ?? {};
  const configHome = claudeHome(runtime, userHome);
  if (!customEndpoint && authStatus(account) === "unauthenticated") {
    return {
      installed: true, version, auth: "unauthenticated", models,
      error: runtime.home
        ? "Claude could not authenticate. For subscription login, run `claude auth login` with CLAUDE_CONFIG_DIR set " +
          `to ${JSON.stringify(configHome)}, then start a new thread. For API-key authentication, check this ` +
          "instance's configured credentials."
        : signedOut,
    };
  }
  // A proxy's token reads as an API key; the endpoint is what it is for.
  const authLabel = account.apiProvider === "bedrock" ? "Amazon Bedrock"
    : customEndpoint ? "Custom API endpoint" : accountLabel(account);
  return {
    installed: true, version, auth: "authenticated", supportsLimits: supportsLimits(account, customEndpoint),
    ...(authLabel && { authLabel }),
    ...(typeof account.email === "string" && account.email && { email: account.email }), models,
  };
}

/** Reads the configured Claude Code account's /usage windows without submitting a turn. */
export async function readLimits({ runtime = {}, cwd } = {}, overrides = {}) {
  try {
    const program = locate(runtime, cwd, overrides);
    const env = claudeEnvironment(runtime, program.folders);
    return await probe({ query: overrides.query ?? sdkQuery }, { path: program.path, runtime, env, cwd }, probeTimeout,
      async (query, { init, customEndpoint }) => {
        const account = init.account ?? {};
        if (!customEndpoint && authStatus(account) === "unauthenticated") return { error: "signed_out" };
        if (!supportsLimits(account, customEndpoint)) return { error: "unavailable" };
        const usage = await query.usage_EXPERIMENTAL_MAY_CHANGE_DO_NOT_RELY_ON_THIS_API_YET({ skipBehaviors: true });
        if (!usage?.rate_limits_available) return { error: "unavailable" };
        const windows = claudeWindows(usage.rate_limits);
        if (!windows.length) return { error: "unavailable" };
        const plan = usage.subscription_type;
        return { ...(typeof plan === "string" && /^[\w .+-]{1,40}$/.test(plan) && { plan }), windows };
      });
  } catch {
    return { error: "unavailable" };
  }
}

// Starts Claude Code with a prompt that never comes, reads its account or usage and closes it again.
async function probe(sdk, { path, runtime, env, cwd }, timeout, read = (_query, info) => info) {
  const userHome = env.HOME || homedir();
  const directory = cwd && isDirectory(cwd) ? cwd : userHome;
  const { flags } = parseLaunchArguments(runtime.launchArgs);
  // Account selection follows the instance's settings. Thread-only flags such as --resume or --mcp-config
  // would change the lifecycle of this prompt-free query.
  const settings = readLaunchSettings(flags.settings, { cwd: directory, userHome });
  const settingSources = typeof flags["setting-sources"] === "string"
    ? flags["setting-sources"].split(",").map((source) => source.trim()).filter(Boolean) : ["user", "project", "local"];
  const configHome = claudeHome(runtime, userHome);
  const baseURL = settings?.env?.ANTHROPIC_BASE_URL ?? env.ANTHROPIC_BASE_URL ??
    (settingSources.includes("local") ? settingsEnv(join(directory, ".claude/settings.local.json")).ANTHROPIC_BASE_URL : undefined) ??
    (settingSources.includes("project") ? settingsEnv(join(directory, ".claude/settings.json")).ANTHROPIC_BASE_URL : undefined) ??
    (settingSources.includes("user") ? settingsEnv(join(configHome, "settings.json")).ANTHROPIC_BASE_URL : undefined);
  const customEndpoint = customEndpointHost(baseURL) !== undefined;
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
    return await within(q.initializationResult().then((init) => read(q, { init, customEndpoint })), timeout);
  } finally {
    abort.abort();
    try { q.close(); } catch { /* already closed */ }
    await within(exited, closeTimeout).catch(() => {});
  }
}

function locate(runtime, cwd, overrides) {
  try {
    return (overrides.findAgent ?? findAgent)("claude", {
      binaryPath: runtime.binaryPath, cwd, env: runtime.env ?? process.env, label: "Claude Agent CLI",
    });
  } catch (error) {
    if (error?.code === "not_installed") throw new AgentError("not_installed", notFound);
    throw error;
  }
}

/** The environment Claude Code runs with: the agent's, which leaves out a parent Claude session's variables. */
export function claudeEnvironment(runtime, folders) {
  const env = agentEnvironment({ env: runtime.env ?? process.env, folders });
  // HOME stays: changing it hides the login Claude Code keeps in the macOS keychain.
  if (runtime.home) env.CLAUDE_CONFIG_DIR = expandHome(runtime.home, runtime.env?.HOME || homedir());
  return env;
}

function claudeHome(runtime, userHome) {
  if (runtime.home) return expandHome(runtime.home, userHome);
  const inherited = (runtime.env ?? process.env).CLAUDE_CONFIG_DIR?.trim();
  return inherited ? resolve(inherited) : join(userHome, ".claude");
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

function compareVersions(left, right) {
  const a = left.split(/[.-]/).map(Number);
  const b = right.split(/[.-]/).map(Number);
  for (let index = 0; index < 3; index += 1) {
    if ((a[index] || 0) !== (b[index] || 0)) return (a[index] || 0) - (b[index] || 0);
  }
  return 0;
}

const modelKey = (id) => id.replace(/\[[^\]]*\]$/, "").trim().toLowerCase();

/** T3 Code's Claude models this Claude Code can run, then any other model it reports. */
export function modelList(version, reported = []) {
  const listed = catalog.filter(({ minVersion }) => !minVersion || !version || compareVersions(version, minVersion) >= 0);
  const known = new Set(catalog.flatMap(({ id, aliases }) => [id, ...aliases]).map(modelKey));
  const models = listed.map(({ id, name, efforts, defaultEffort, legacy }) => ({
    id, name, ...(efforts && { efforts: [...efforts], defaultEffort }), ...(legacy && { isLegacy: true }),
  }));
  for (const info of Array.isArray(reported) ? reported : []) {
    const id = typeof info?.value === "string" ? info.value.trim() : "";
    // `default` points at Claude Code's own default model; it is not a model.
    if (!id || id === "default") continue;
    const keys = [id, typeof info.resolvedModel === "string" ? info.resolvedModel : ""].filter(Boolean).map(modelKey);
    if (keys.some((key) => known.has(key))) continue;
    for (const key of keys) known.add(key);
    const efforts = info.supportsEffort && Array.isArray(info.supportedEffortLevels)
      ? info.supportedEffortLevels.filter((level) => claudeEfforts.includes(level)) : [];
    const name = (typeof info.displayName === "string" && info.displayName.trim()) || id;
    models.push({ id, name, ...(efforts.length && { efforts }) });
  }
  const preferred = models.find(({ id }) => id === defaultModel) ?? models[0];
  if (preferred) preferred.isDefault = true;
  return models;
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

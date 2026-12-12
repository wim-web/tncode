import { existsSync } from "node:fs";
import { homedir } from "node:os";
import { basename, isAbsolute, join, relative } from "node:path";
import { AgentError, agentEnvironment, expandHome, findAgent, launchArguments, programVersion } from "./agent-exec.mjs";
import { withChatInstructions } from "./chat-instructions.mjs";
import { tokenCount } from "./context-usage.mjs";
import { JsonRpcProcess } from "./json-rpc.mjs";
import { createCodexSubagents, isWorkingSubagent } from "./provider-subagents.mjs";
import { mentionRange, skillMentionPattern } from "./skill-mentions.mjs";

// Codex through `codex app-server`, as T3 Code's CodexAdapterV2 runs it: one app-server per tncode thread, the
// permission mode sent with every turn, and Codex's approval, app access and question requests shown as tncode cards.

const clientInfo = { name: "tncode", title: "tncode", version: "1.0.0" };
const label = "Codex CLI";
const subagentInstructions = "When your answer depends on a subagent that is still working, use wait_agent and " +
  "read its report before sending your final answer.";
const initializeTimeout = 30_000;
// Session setup and turn start answer promptly; silence this long means a wedged app-server.
const requestTimeout = 120_000;
// request_secret can wait an hour; keep Codex's MCP timeout above that.
const mcpToolTimeout = 65 * 60;
const statusTimeout = 28_000;
const interruptGrace = 5_000;
const maxDiff = 60_000;
const limitWindowKinds = new Map([[5 * 60, "session"], [7 * 24 * 60, "weekly"], [30 * 24 * 60, "monthly"]]);

// tncode's effort names and Codex's. Codex calls "off" none; efforts tncode has no name for are left out.
const toCodexEffort = {
  off: "none", minimal: "minimal", low: "low", medium: "medium", high: "high", xhigh: "xhigh", max: "max", ultra: "ultra",
  persistent: "persistent",
};
const fromCodexEffort = Object.fromEntries(Object.entries(toCodexEffort).map(([ours, theirs]) => [theirs, ours]));

const object = (value) => value !== null && typeof value === "object" && !Array.isArray(value);
const text = (value) => typeof value === "string" && value.trim() ? value.trim() : undefined;
const list = (value) => Array.isArray(value) ? value : [];

/** The approval policy, reviewer and sandbox every turn carries for T3 Code's permission modes. */
export function turnPermissions(permission) {
  const workspace = { type: "workspaceWrite" };
  switch (permission) {
    case "supervised":
      return { approvalPolicy: "untrusted", approvalsReviewer: "user", sandboxPolicy: { type: "readOnly" } };
    case "autoAcceptEdits":
      return { approvalPolicy: "on-request", approvalsReviewer: "user", sandboxPolicy: workspace };
    case "auto":
      return { approvalPolicy: "on-request", approvalsReviewer: "auto_review", sandboxPolicy: workspace };
    case "fullAccess":
      return {
        // `never` also rejects browser and app access prompts before tncode sees them.
        approvalPolicy: { granular: {
          mcp_elicitations: true, request_permissions: false, rules: false, sandbox_approval: false,
          skill_approval: false,
        } },
        approvalsReviewer: "user",
        sandboxPolicy: { type: "dangerFullAccess" },
      };
  }
  throw new Error("This thread has unknown permissions.");
}

function findCodex({ binaryPath, cwd, env }) {
  try {
    return findAgent("codex", { binaryPath, cwd, env, label });
  } catch (error) {
    if (binaryPath || error.code !== "not_installed" || process.platform !== "darwin") throw error;
    // The Codex and ChatGPT desktop apps bundle the CLI without putting it on PATH.
    const bundled = ["/Applications", join(env.HOME || homedir(), "Applications")].flatMap((folder) => [
      join(folder, "Codex.app/Contents/Resources/codex"),
      join(folder, "Codex.app/Contents/MacOS/codex"),
      join(folder, "ChatGPT.app/Contents/Resources/codex-cli/bin/codex"),
    ]);
    for (const candidate of bundled.filter((path) => existsSync(path))) {
      try { return findAgent("codex", { binaryPath: candidate, cwd, env, label }); } catch { /* try the next app */ }
    }
    throw error;
  }
}

/** Starts `codex app-server` and completes the initialize handshake. */
async function connect({ runtime = {}, cwd, found, onNotification, onRequest, onClose, timeoutMs = initializeTimeout }) {
  const env = runtime.env ?? process.env;
  const { path, folders } = found ?? findCodex({ binaryPath: runtime.binaryPath, cwd, env });
  // T3 unsubscribes only when it unloads a thread; Codex's own unload delay would stack on that.
  const args = ["app-server", "-c", "thread_unload_delay_secs=0", ...launchArguments(runtime.launchArgs)];
  const extra = runtime.home ? { CODEX_HOME: expandHome(runtime.home, env) } : {};
  const childEnv = agentEnvironment({ env, folders, extra });
  const rpc = new JsonRpcProcess({
    path, args, cwd, env: childEnv, label: "Codex app-server", onNotification, onRequest, onClose,
  });
  rpc.start();
  try {
    let initialized;
    try {
      initialized = await rpc.call("initialize", {
        clientInfo,
        capabilities: { experimentalApi: true, optOutNotificationMethods: ["turn/diff/updated"] },
      }, { timeoutMs });
    } catch (error) {
      if (error.rpcCode !== -32600 || !/already initialized/i.test(error.message)) throw error;
    }
    await rpc.notify("initialized");
    return { rpc, path, env: childEnv, initialized: initialized ?? {} };
  } catch (error) {
    await rpc.close();
    throw error;
  }
}

async function listModels(rpc, timeoutMs) {
  const models = [];
  const cursors = new Set();
  let cursor;
  do {
    const page = await rpc.call("model/list", cursor ? { cursor } : {}, { timeoutMs });
    models.push(...list(page?.data).filter(object));
    cursor = text(page?.nextCursor);
    if (cursors.has(cursor)) break;
    cursors.add(cursor);
  } while (cursor);
  return models;
}

const modelID = (model) => text(model.model) ?? text(model.id);

// T3's names: "gpt-5.5-codex" reads "GPT-5.5-Codex".
const modelName = (name) => name.replace(/^gpt/i, "GPT").replace(/-([a-z])/g, (_, letter) => "-" + letter.toUpperCase());

function planLabel(planType) {
  switch (planType) {
    case "free": return "ChatGPT Free Subscription";
    case "go": return "ChatGPT Go Subscription";
    case "plus": return "ChatGPT Plus Subscription";
    case "pro": return "ChatGPT Pro 200 Subscription";
    case "prolite": return "ChatGPT Pro 100 Subscription";
    case "promax": return "ChatGPT Pro 500 Subscription";
    case "self_serve_business_prolite": return "ChatGPT Business Premium Subscription";
    case "team":
    case "self_serve_business_usage_based":
    case "business": return "ChatGPT Business Subscription";
    case "ent26":
    case "enterprise_cbp_automation":
    case "enterprise_cbp_usage_based":
    case "enterprise": return "ChatGPT Enterprise Subscription";
    case "edu":
    case "edu_plus":
    case "edu_pro": return "ChatGPT Edu Subscription";
    case "unknown": return "ChatGPT Subscription";
  }
}

function accountLabel(account) {
  if (account?.type === "apiKey") return "OpenAI API Key";
  if (account?.type === "amazonBedrock") return "Amazon Bedrock";
  if (account?.type === "chatgpt") return planLabel(account.planType);
}

function supportsLimits(account) {
  return account?.type === "chatgpt";
}

function probeFolder(cwd, env) {
  return cwd && isAbsolute(cwd) && existsSync(cwd) ? cwd : env.HOME || homedir();
}

function subscriptionLimits(response) {
  // rateLimits is the legacy single-bucket view. The newer map distinguishes Codex usage from other allowances.
  const snapshot = response?.rateLimitsByLimitId?.codex ?? response?.rateLimits;
  if (!object(snapshot)) return { error: "unavailable" };
  const windows = [];
  for (const id of ["primary", "secondary"]) {
    const entry = snapshot[id];
    if (!Number.isFinite(entry?.usedPercent)) continue;
    const windowMinutes = entry.windowDurationMins;
    const kind = limitWindowKinds.get(windowMinutes) ?? "other";
    const resetsAt = Number.isSafeInteger(entry.resetsAt) && new Date(entry.resetsAt * 1000).toJSON();
    windows.push({
      id, kind, usedPercent: Math.min(100, Math.max(0, entry.usedPercent)),
      ...(Number.isSafeInteger(windowMinutes) && windowMinutes > 0 && { windowMinutes }),
      ...(resetsAt && { resetsAt }),
    });
  }
  const plan = text(snapshot.planType);
  return { ...(plan && { plan }), windows };
}

export async function readLimits({ runtime = {}, cwd } = {}) {
  const deadline = Date.now() + statusTimeout;
  const remaining = () => Math.max(1, deadline - Date.now());
  const { rpc } = await connect({ runtime, cwd: probeFolder(cwd, runtime.env ?? process.env), timeoutMs: remaining() });
  try {
    const account = await rpc.call("account/read", { refreshToken: false }, { timeoutMs: remaining() });
    if (!account?.account && account?.requiresOpenaiAuth) return { error: "signed_out" };
    if (!supportsLimits(account?.account)) return { error: "unavailable" };
    return subscriptionLimits(await rpc.call("account/rateLimits/read", undefined, { timeoutMs: remaining() }));
  } finally {
    await rpc.close();
  }
}

// Codex's id for its standard speed, which turn/start takes to switch a faster tier off.
const standardTier = "default";
// T3 Code's SERVICE_TIER_DESCRIPTIONS: its wording replaces Codex's for these tiers.
const tierDescriptions = { ultrafast: "Even faster, more expensive" };
// T3 Code's CYBER_ACCESS_PROGRAM_LABELS.
const cyberAccessLabels = { standard: "Standard", daybreakBlue: "Daybreak Blue", daybreakRed: "Daybreak Red" };

/** The faster speeds Codex lists for a model, as T3 Code's mapCodexModelCapabilities reads them. */
function serviceTiers(model) {
  const tiers = list(model.serviceTiers).filter((tier) => object(tier) && text(tier.id));
  const listed = tiers.length
    ? tiers.map((tier) => ({ id: text(tier.id), name: text(tier.name) ?? text(tier.id), description: text(tier.description) }))
    // Codex before `serviceTiers` named only the ids.
    : list(model.additionalSpeedTiers).map(text).filter(Boolean).map((id) => ({ id, name: id === "fast" ? "Fast" : id }));
  return listed.filter(({ id }) => id !== standardTier).map(({ id, name, description }) => {
    const shown = tierDescriptions[id] ?? description;
    return { id, label: name, ...(shown && { description: shown }) };
  });
}

/**
 * The speed a model runs at without a choice, as T3 Code's applyConfiguredCodexServiceTier picks it: `service_tier`
 * in the user's Codex config when the model offers it ("fast" also names Codex's "priority" tier), else the
 * catalog's default for the model, else the standard speed.
 */
function defaultServiceTier(model, tiers, configured) {
  const ids = [standardTier, ...tiers.map(({ id }) => id)];
  const fromConfig = text(configured) && ids.find((id) => id === configured || (configured === "fast" && id === "priority"));
  return fromConfig ?? (ids.includes(model.defaultServiceTier) ? model.defaultServiceTier : standardTier);
}

/**
 * The options Codex offers for a model besides its effort, as T3 Code's mapCodexModelCapabilities,
 * applyConfiguredCodexServiceTier and applyConfiguredCodexCyberAccess describe them: its speeds, and the cyber access
 * programs it lists unless an API key account has them turned off. `config` is the user's Codex config, when read.
 */
export function codexModelOptions(model, { config, account } = {}) {
  const options = [];
  const tiers = serviceTiers(model ?? {});
  if (tiers.length) {
    options.push({
      id: "serviceTier", label: "Service Tier", type: "select",
      options: [{ id: standardTier, label: "Standard" }, ...tiers],
      currentValue: defaultServiceTier(model, tiers, config?.service_tier),
    });
  }
  const programs = [...new Set(list(model?.availableAccessPrograms?.cyber).map(text).filter(Boolean))];
  const turnedOff = account?.type === "apiKey" && (!config || config.features?.api_key_cyber_access_programs === false);
  if (programs.length && !turnedOff) {
    const ids = programs.includes("standard") ? programs : ["standard", ...programs];
    // `daybreak = true` prefers a Daybreak program, Blue before Red, as Codex does.
    const daybreak = config?.daybreak === true ? ["daybreakBlue", "daybreakRed"].find((id) => ids.includes(id)) : undefined;
    options.push({
      id: "cyberAccessProgram", label: "Cyber Access", type: "select",
      options: ids.map((id) => ({ id, label: cyberAccessLabels[id] ?? id })),
      // Without the config the default is unknown, so none is marked.
      ...(config && { currentValue: daybreak ?? (programs.includes("standard") ? "standard" : programs[0]) }),
    });
  }
  return options;
}

/** The chosen value of an option the model offers, or undefined when it offers no such option or value. */
function offeredValue(options, chosen, id) {
  const value = chosen?.[id];
  const option = options.find((entry) => entry.id === id);
  if (option?.type === "select") return option.options.some((entry) => entry.id === value) ? value : undefined;
  return option?.type === "boolean" && typeof value === "boolean" ? value : undefined;
}

function statusModel(model, context) {
  const id = modelID(model);
  if (!id) return;
  const efforts = [...new Set(list(model.supportedReasoningEfforts)
    .map((option) => fromCodexEffort[option?.reasoningEffort]).filter(Boolean))];
  const defaultEffort = fromCodexEffort[model.defaultReasoningEffort];
  const options = codexModelOptions(model, context);
  return {
    id,
    name: modelName(text(model.displayName) ?? id),
    ...(efforts.length && { efforts }),
    ...(defaultEffort && efforts.includes(defaultEffort) && { defaultEffort }),
    ...(options.length && { options }),
    ...(model.isDefault === true && { isDefault: true }),
  };
}

/**
 * Whether Codex is installed and signed in, and its models. It reads Codex's local state and model catalog only, sends
 * no prompt, and stops the app-server before returning.
 */
export async function status({ runtime = {}, cwd } = {}) {
  const env = runtime.env ?? process.env;
  const folder = probeFolder(cwd, env);
  const deadline = Date.now() + statusTimeout;
  const remaining = () => Math.max(1, deadline - Date.now());
  let found;
  try {
    found = findCodex({ binaryPath: runtime.binaryPath, cwd: folder, env });
  } catch (error) {
    return { installed: false, auth: "unknown", models: [], error: error.message };
  }
  const version = (connection) => connection?.initialized.userAgent?.match(/\/(\d+\.\d+\.\d+[^\s]*)/)?.[1] ??
    programVersion(found.path, { env: connection?.env ?? agentEnvironment({ env, folders: found.folders }) });
  let connection;
  try {
    connection = await connect({ runtime, cwd: folder, found, timeoutMs: remaining() });
    const { rpc } = connection;
    const account = await rpc.call("account/read", { refreshToken: false }, { timeoutMs: remaining() });
    const known = version(connection);
    const installed = { installed: true, ...(known && { version: known }), executablePath: found.path };
    if (!account?.account && account?.requiresOpenaiAuth) {
      const home = runtime.home && expandHome(runtime.home, env);
      const login = home ? `\`codex login\` with CODEX_HOME set to ${JSON.stringify(home)}` : "`codex login`";
      return {
        ...installed, auth: "unauthenticated", models: [],
        error: `Codex CLI is not authenticated. Run ${login} and try again.`,
      };
    }
    const authLabel = accountLabel(account?.account);
    const signedIn = {
      ...installed, auth: account?.account ? "authenticated" : "unknown", ...(authLabel && { authLabel }),
      supportsLimits: supportsLimits(account?.account),
    };
    try {
      const [models, config] = await Promise.all([
        listModels(rpc, remaining()),
        rpc.call("config/read", { cwd: folder, includeLayers: false }, { timeoutMs: remaining() }).catch(() => undefined),
      ]);
      const context = { config: object(config?.config) ? config.config : undefined, account: account?.account };
      return { ...signedIn, models: models.map((model) => statusModel(model, context)).filter(Boolean) };
    } catch {
      return { ...signedIn, models: [], error: "Codex did not return its model catalog in time." };
    }
  } catch (error) {
    // Old CLIs can exit before initialize reports the version.
    const known = version(connection);
    return {
      installed: true, ...(known && { version: known }), auth: "unknown", models: [],
      error: error?.code === "timeout" ? "Timed out while checking Codex app-server provider status."
        : `Codex app-server provider probe failed: ${String(error?.message || "unknown error").replace(/\.$/, "")}.`,
    };
  } finally {
    await connection?.rpc.close();
  }
}

/** T3 Code's parseCodexSkillsListResponse: the skills `skills/list` found for the thread's folder. */
export function codexSkills(response, cwd) {
  const data = list(response?.data);
  const entry = data.find((item) => item?.cwd === cwd);
  return (entry ? list(entry.skills) : data.flatMap((item) => list(item?.skills))).flatMap((skill) => {
    if (!object(skill) || typeof skill.name !== "string" || !skill.name) return [];
    const shortDescription = skill.shortDescription ?? skill.interface?.shortDescription ?? undefined;
    return [{
      name: skill.name,
      path: skill.path,
      enabled: skill.enabled,
      ...(skill.description && { description: skill.description }),
      ...(skill.scope && { scope: skill.scope }),
      ...(skill.interface?.displayName && { displayName: skill.interface.displayName }),
      ...(shortDescription && { shortDescription }),
    }];
  });
}

/**
 * Codex reads a skill only as `$name`, and the composer also takes other currency signs (T3 Code's
 * codexSkillMentionText). Only the part the user typed changes.
 */
export function codexSkillMentionText(prompt, range) {
  const { from, to } = mentionRange(range, prompt);
  return prompt.slice(0, from) + prompt.slice(from, to).replace(skillMentionPattern, "$1$$$2") + prompt.slice(to);
}

function userInput(prompt, images = []) {
  return [
    ...(prompt ? [{ type: "text", text: prompt, text_elements: [] }] : []),
    ...images.map(({ mimeType, data }) => ({ type: "image", url: `data:${mimeType};base64,${data}` })),
  ];
}

function shortPath(path, cwd) {
  if (typeof path !== "string") return "";
  const local = isAbsolute(path) ? relative(cwd, path) : path;
  return local && !local.startsWith("..") && !isAbsolute(local) ? local : path;
}

function oneLine(value, limit = 160) {
  const line = String(value).replace(/\s+/g, " ").trim();
  return line.length > limit ? line.slice(0, limit - 1) + "…" : line;
}

// Codex runs commands as `/bin/zsh -lc '…'`; show the script, as T3 Code does, when the quoting is whole.
function commandText(command) {
  let tokens;
  try { tokens = launchArguments(command); } catch { return command; }
  const shell = tokens.length === 3 && ["bash", "zsh", "sh", "dash", "fish"].includes(basename(tokens[0]));
  return shell && ["-c", "-lc"].includes(tokens[1]) && tokens[2].trim() ? tokens[2] : command;
}

function webSearchQuery(item) {
  const action = object(item.action) ? item.action : {};
  return text(item.query) ?? text(action.query) ?? text(list(action.queries).join(", ")) ?? text(action.url) ??
    text(action.pattern);
}

/** The short line the app shows while a tool runs. */
function activityLabel(item, cwd) {
  const named = (...parts) => parts.filter((part) => typeof part === "string" && part).join("/") || undefined;
  switch (item?.type) {
    case "commandExecution":
      return text(item.command) && oneLine(commandText(item.command));
    case "fileChange": {
      const paths = list(item.changes).map((change) => shortPath(change?.path, cwd)).filter(Boolean);
      return paths.length ? `edit ${paths[0]}` + (paths.length > 1 ? ` and ${paths.length - 1} more` : "") : "edit";
    }
    case "mcpToolCall":
      return named(item.server, item.tool);
    case "dynamicToolCall":
      return named(item.namespace, item.tool);
    case "webSearch": {
      const query = webSearchQuery(item);
      return query ? `web search: ${oneLine(query)}` : "web search";
    }
  }
}

function changeDetails(changes, cwd) {
  const lines = list(changes).map((change) => {
    const kind = change?.kind?.type ?? "update";
    const move = kind === "update" && change.kind.move_path ? ` -> ${shortPath(change.kind.move_path, cwd)}` : "";
    return `${kind} ${shortPath(change?.path, cwd)}${move}`;
  });
  if (!lines.length) return ["(changes not shown)"];
  let diff = list(changes).map((change) => typeof change?.diff === "string" ? change.diff.replace(/\n?$/, "\n") : "")
    .join("\n").trimEnd();
  if (diff.length > maxDiff) diff = diff.slice(0, maxDiff) + "\n… (diff shortened)";
  return [...lines, ...(diff ? ["", diff] : [])];
}

function fileSystemPath(path) {
  if (typeof path === "string") return path;
  if (path?.type === "path") return path.path;
  if (path?.type === "glob_pattern") return path.pattern;
  const special = path?.value;
  switch (special?.kind) {
    case "root": return "/ (entire filesystem)";
    case "slash_tmp": return "/tmp";
    case "tmpdir": return "temporary directory";
    case "minimal": return "minimal system paths";
    case "project_roots": return ["project roots", special.subpath].filter(Boolean).join("/");
  }
  return [special?.path, special?.subpath].filter(Boolean).join("/") || "unknown path";
}

function permissionLines(permissions) {
  // Codex may list a path both in the legacy read/write lists and in `entries`.
  const lines = new Set();
  const files = object(permissions?.fileSystem) ? permissions.fileSystem : {};
  for (const access of ["read", "write"]) {
    for (const path of list(files[access])) lines.add(`${access} ${fileSystemPath(path)}`);
  }
  for (const entry of list(files.entries)) lines.add(`${entry?.access} ${fileSystemPath(entry?.path)}`);
  if (permissions?.network?.enabled) lines.add("network");
  return [...lines];
}

function permissionTool(lines) {
  if (lines.some((line) => line.startsWith("write "))) return "write access";
  if (lines.some((line) => line.startsWith("read "))) return "read access";
  return lines.includes("network") ? "network access" : "access";
}

// MCP elicitation answers, as T3 Code's CodexMcpElicitation.ts builds them for Computer Use and app access prompts.
function persistence(value) {
  const lower = String(value).toLowerCase();
  if (lower.includes("session")) return "session";
  if (["always", "permanent", "forever", "persistent"].some((word) => lower.includes(word))) return "always";
}

function elicitationForm(params) {
  const schema = params.requestedSchema;
  if (params.mode === "url" || !object(schema)) return;
  if (schema.properties !== undefined && !object(schema.properties)) return;
  if (schema.required != null && !Array.isArray(schema.required)) return;
  return schema;
}

function fieldOptions(field) {
  const values = Array.isArray(field?.oneOf) ? field.oneOf.map((option) => option?.const) : list(field?.enum);
  return values.filter((value) => typeof value === "string");
}

const allowOnce = /^(?:once|accept|approve|allow)(?:[_\s-]*(?:once(?:[_\s-]*only)?|this[_\s-]*time))?$/i;

/** Accepts the request for this time only, or cancels it when tncode cannot fill in the form. */
export function elicitationAcceptance(params) {
  // tncode cannot answer a page, and `decline` would be saved as the user's refusal.
  if (params.mode === "url") return { action: "cancel" };
  const form = elicitationForm(params);
  const content = {};
  for (const [key, field] of Object.entries(form?.properties ?? {})) {
    const once = fieldOptions(field).find((value) => allowOnce.test(value.trim()) && !persistence(value));
    const remembers = persistence(key) || key.toLowerCase() === "persist" || persistence(field?.title ?? "") ||
      persistence(field?.description ?? "");
    if (once) content[key] = once;
    else if (field?.type === "boolean" && remembers) content[key] = false;
    else if (field?.default !== undefined && field.default !== null) content[key] = field.default;
  }
  if (form?.required?.some((key) => !Object.hasOwn(content, key))) return { action: "cancel" };
  return { action: "accept", ...(form && { content }) };
}

function elicitationApp(params) {
  const meta = object(params._meta) ? params._meta : {};
  return [
    meta.app_name, meta.appName, meta.app, meta.target?.app, meta.target?.name, meta.tool_params?.app_name,
    meta.tool_params?.app, params.message?.match(/^Allow ChatGPT to use (.+?)\?$/i)?.[1], meta.connector_name,
    meta.connectorName, params.serverName,
  ].map(text).find(Boolean) ?? "app access";
}

/** Codex's request_user_input questions as tncode question cards. */
function askQuestions(questions) {
  return questions.map((question) => ({
    header: text(question.header) ?? "Question",
    prompt: text(question.question) ?? text(question.header) ?? "Codex has a question.",
    options: list(question.options).filter((option) => text(option?.label)).map((option) => ({
      label: option.label, ...(text(option.description) && { description: option.description }),
    })),
  }));
}

/** The card's answers in Codex's shape, by Codex's question ids. */
function codexAnswers(questions, result) {
  if (result?.status !== "answered") return {};
  const answers = {};
  for (const answer of list(result.answers)) {
    const question = questions[Number(answer?.questionID) - 1];
    if (typeof question?.id !== "string") continue;
    const values = typeof answer.text === "string" ? [answer.text] : list(answer.selected);
    answers[question.id] = { answers: values.map(String) };
  }
  return answers;
}

function mcpEntry(mcp) {
  // Codex splits config override keys on every dot.
  const name = typeof mcp.name === "string" && /^[A-Za-z0-9_-]+$/.test(mcp.name) ? mcp.name : "tncode";
  const authorization = mcp.headers?.Authorization;
  return [`mcp_servers.${name}`, {
    url: mcp.url,
    ...(typeof authorization === "string" && { http_headers: { Authorization: authorization } }),
    tool_timeout_sec: mcpToolTimeout,
  }];
}

/**
 * How full Codex's context is, from thread/tokenUsage/updated as T3 Code reads it: the last model call's total tokens
 * (its whole input and output) against the model's context window, when Codex reports one.
 */
export function codexContextUsage(tokenUsage) {
  if (!object(tokenUsage) || !object(tokenUsage.last)) return undefined;
  const { last } = tokenUsage;
  const input = tokenCount(last.inputTokens);
  const output = tokenCount(last.outputTokens);
  const usedTokens = tokenCount(last.totalTokens) ??
    (input === undefined && output === undefined ? undefined : (input ?? 0) + (output ?? 0));
  if (usedTokens === undefined) return undefined;
  const maxTokens = tokenCount(tokenUsage.modelContextWindow);
  return { usedTokens, ...(maxTokens > 0 && { maxTokens }) };
}

/** Opens a tncode thread on Codex. A saved thread resumes now; a new one starts with its first turn. */
/**
 * Codex's background terminals: commands its unified exec left running past their call, which the app shows as its
 * background commands. T3 Code shows none for Codex; Codex lists them in its experimental
 * thread/backgroundTerminals API, which has no notification. Poll while a turn or terminal runs and refresh at turn
 * completion. `report` gets [{ id, kind: "command", label, startedAt, command }] whenever they change.
 * A Codex without the API reads as having none.
 */
export function codexBackgroundTerminals({ read, report, isTurnActive = () => false, clock = Date.now, intervalMs = 3000,
  schedule = setTimeout, cancel = clearTimeout }) {
  const firstSeen = new Map();
  let reported = "[]";
  let timer;
  let reading;
  let unsupported = false;
  let stopped = false;

  function publish(terminals) {
    if (stopped) return;
    const seen = new Map();
    const tasks = [];
    for (const terminal of terminals.slice(0, 50)) {
      const id = terminal?.processId;
      if (typeof id !== "string" || !id || seen.has(id)) continue;
      const command = typeof terminal.command === "string" ? terminal.command.trim() : "";
      seen.set(id, firstSeen.get(id) ?? clock());
      tasks.push({ id, kind: "command", label: command.slice(0, 500), startedAt: seen.get(id), ...(command && { command }) });
    }
    firstSeen.clear();
    for (const [id, at] of seen) firstSeen.set(id, at);
    const json = JSON.stringify(tasks);
    if (json !== reported) {
      reported = json;
      report(tasks);
    }
  }

  function schedulePoll() {
    if (timer || reading || unsupported || stopped || !(isTurnActive() || firstSeen.size)) return;
    timer = schedule(() => { timer = undefined; void refresh(); }, intervalMs);
    timer?.unref?.();
  }

  async function refresh() {
    if (reading) await reading;
    if (unsupported || stopped) return;
    reading ??= (async () => {
      if (timer) cancel(timer);
      timer = undefined;
      try {
        publish(await read() ?? []);
      } catch (error) {
        if (error?.rpcCode === -32601 || /method not found|unknown variant|experimental/i.test(error?.message ?? "")) {
          unsupported = true;
          publish([]);
        }
      }
    })().finally(() => {
      reading = undefined;
      schedulePoll();
    });
    return reading;
  }

  return {
    refresh,
    schedulePoll,
    get unsupported() { return unsupported; },
    stop() {
      stopped = true;
      if (timer) cancel(timer);
      timer = undefined;
    },
  };
}

export async function open(options) {
  const { cwd, model, effort, modelOptions, permission, interactionMode, mcp, runtime, host } = options;
  const policy = turnPermissions(permission);
  let codexEffort = toCodexEffort[effort];
  // The chosen speed and cyber access program, sent with every turn once the catalog shows the model offers them.
  const chosenOptions = {};
  const fullAccess = permission === "fullAccess";
  let threadId = typeof options.session === "string" && options.session ? options.session : undefined;
  // T3 Code's resume fallback: Codex could not resume the saved thread, so the first turn starts a new one, which the
  // worker gives the thread's history.
  let lost = false;
  let starting;
  let active;
  let closed = false;
  // Late notifications from a turn that already ended must not bind to the next one.
  const endedTurns = new Set();
  // The app shows one card at a time, and Codex can ask about parallel tool calls at once.
  let cards = Promise.resolve();
  const oneCard = (show) => {
    const shown = cards.then(show);
    cards = shown.catch(() => {});
    return shown;
  };

  const running = () => active && !active.ended ? active : undefined;
  // Codex's own subagents (spawnAgent), each a child thread in tncode, as T3 Code's CodexAdapterV2 tracks them.
  const subagents = createCodexSubagents(host, { activityLabel: (item) => activityLabel(item, cwd) });
  // Its background terminals, which the app shows as background commands while they run.
  const terminals = codexBackgroundTerminals({
    isTurnActive: () => active?.turnId && !active.ended && !active.waitingFor,
    read: async () => {
      if (!threadId) return [];
      const response = await rpc.call("thread/backgroundTerminals/list", { threadId, limit: 50 }, { timeoutMs: requestTimeout });
      // Codex runs them as `/bin/zsh -lc '…'`: they show as the script, as commands do.
      return (Array.isArray(response?.data) ? response.data : [])
        .map((terminal) => typeof terminal?.command === "string" ? { ...terminal, command: commandText(terminal.command) } : terminal);
    },
    report: (tasks) => host.backgroundTasks?.(tasks),
  });

  function finish(run, error) {
    if (run.ended) return;
    run.ended = true;
    if (run.turnId) endedTurns.add(run.turnId);
    if (error && !run.error) run.error = error;
    run.resolve();
  }

  function remainingMessages(run) {
    const messages = [];
    for (const [id, value] of run.messages) {
      // Codex deltas extend an item, and item/completed or turn/completed can repeat the whole item.
      const saved = run.beforeSteer?.get(id);
      const rest = saved && value.startsWith(saved) ? value.slice(saved.length) : value;
      if (rest.trim()) messages.push([id, rest]);
    }
    return messages;
  }

  function progressSoFar(run) {
    return [run.priorProgress, ...remainingMessages(run).map(([, value]) => value)].filter(Boolean).join("\n\n");
  }

  function notifyText(run, ended = false) {
    const messages = remainingMessages(run);
    const hasAnswer = messages.some(([id]) => {
      const phase = run.items.get(id)?.phase;
      return phase === "final_answer" || (ended && phase === "partial_answer");
    });
    const answer = [], progress = [];
    for (const [id, value] of messages) {
      if (hasAnswer && run.items.get(id)?.phase === "commentary") progress.push(value);
      else answer.push(value);
    }
    run.progress = [run.priorProgress, ...progress].filter(Boolean).join("\n\n");
    const reply = answer.join("\n\n");
    if (reply === run.text) return;
    run.text = reply;
    run.onText?.(reply);
  }

  function bind(run, turnId) {
    run.turnId = turnId;
    terminals.schedulePoll();
    run.bound();
    if (run.signal?.aborted) void interrupt(run);
  }

  // The running turn a notification belongs to; the first one names the turn when turn/start has not answered yet.
  function runFor(params) {
    const run = running();
    if (!run || !object(params) || params.threadId !== threadId) return;
    const turnId = params.turnId ?? params.turn?.id;
    if (typeof turnId !== "string" || endedTurns.has(turnId)) return;
    if (!run.turnId) bind(run, turnId);
    return run.turnId === turnId ? run : undefined;
  }

  function trackItem(run, item, completed) {
    if (!object(item) || typeof item.id !== "string") return;
    if (item.type === "agentMessage" && item.phase == null && run.items.get(item.id)?.phase) {
      item = { ...item, phase: run.items.get(item.id).phase };
    }
    run.items.set(item.id, item);
    if (item.type === "agentMessage") {
      if (completed && typeof item.text === "string") run.messages.set(item.id, item.text);
      else if (!run.messages.has(item.id)) run.messages.set(item.id, typeof item.text === "string" ? item.text : "");
      notifyText(run);
      return;
    }
    const activity = activityLabel(item, cwd);
    if (activity && activity !== run.activities.get(item.id)) {
      run.activities.set(item.id, activity);
      run.onActivity?.(activity);
    }
  }

  function endTurn(run, turn) {
    if (run.ended || run.waitingFor) return;
    void terminals.refresh();
    for (const item of list(turn?.items)) trackItem(run, item, true);
    if (turn?.status === "failed") {
      const error = text(turn.error?.additionalDetails) ?? text(turn.error?.message);
      finish(run, error ?? run.failure ?? "The Codex turn failed.");
    } else if (turn?.status === "interrupted" && !run.signal?.aborted) {
      finish(run, run.failure ?? "Codex stopped the turn.");
    } else {
      if (turn?.status === "completed" && !run.signal?.aborted) {
        const children = subagents.workingFor(run.turnId);
        for (const child of children) run.pendingReports.add(child.threadId);
        if (run.pendingReports.size) {
          run.waitingFor = [...run.pendingReports];
          if (children.length) {
            endedTurns.add(run.turnId);
            return;
          }
        }
      }
      finish(run);
    }
  }

  function onNotification(method, params) {
    if (closed) return;
    // T3 Code reads the thread's token usage as its running turn's, and drops what comes for no running turn.
    if (method === "thread/tokenUsage/updated") {
      const usage = runFor(params) ? codexContextUsage(params.tokenUsage) : undefined;
      if (usage) host.contextUsage?.(usage);
      return;
    }
    // A subagent's file change is approved here too, so its diff is kept for the card.
    if ((method === "item/started" || method === "item/completed") && params?.item?.type === "fileChange") {
      running()?.items.set(params.item.id, params.item);
    }
    // A subagent's own thread goes to its child thread, never into the parent's reply.
    const child = subagents.notification(method, params, threadId);
    const waiting = running();
    if (waiting?.interruptedChildren && method === "turn/started") interruptChildren(waiting);
    if (waiting?.waitingFor?.every((id) => !isWorkingSubagent(subagents.get(id).status))) finish(waiting);
    if (child) return;
    const run = runFor(params);
    if (!run) return;
    switch (method) {
      case "item/agentMessage/delta":
        if (typeof params.itemId !== "string" || typeof params.delta !== "string") return;
        run.messages.set(params.itemId, (run.messages.get(params.itemId) ?? "") + params.delta);
        notifyText(run);
        return;
      case "item/started":
      case "item/completed":
        if (params.item?.type === "subAgentActivity" && params.item.kind === "completed") {
          if (subagents.get(params.item.agentThreadId)) run.pendingReports.add(params.item.agentThreadId);
        } else if (method === "item/completed" && ["collabAgentToolCall", "commandExecution", "fileChange",
          "mcpToolCall", "dynamicToolCall", "webSearch"].includes(params.item?.type)) {
          run.pendingReports.clear();
        }
        trackItem(run, params.item, method === "item/completed");
        // A finished compaction: Codex does not count what it left, so the context is unknown until the next usage.
        if (method === "item/completed" && params.item?.type === "contextCompaction") host.contextCompaction?.();
        return;
      case "error":
        // Codex retries dropped streams itself and reports each attempt here.
        if (params.willRetry === false) {
          run.failure = text(params.error?.additionalDetails) ?? text(params.error?.message) ?? run.failure;
        }
        return;
      case "turn/completed":
        endTurn(run, params.turn);
    }
  }

  const approve = (tool, lines) => oneCard(async () =>
    running() ? await host.approve({ tool, details: lines.join("\n") }) === true : false);

  async function onRequest(method, params = {}) {
    switch (method) {
      case "item/commandExecution/requestApproval": {
        // Full access is granular, so Codex still asks before commands it deems dangerous; those run. Managed-network
        // asks enforce the user's allowlist, so they still come to the user.
        const network = object(params.networkApprovalContext) ? params.networkApprovalContext : undefined;
        if (fullAccess && !network && !list(params.proposedNetworkPolicyAmendments).length && running()) {
          return { decision: "accept" };
        }
        const allowed = await approve("bash", [
          text(params.command) ?? "(command not shown)",
          ...(text(params.cwd) ? [`cwd ${params.cwd}`] : []),
          ...(network ? [`network ${network.protocol ?? ""} ${network.host ?? ""}`.trimEnd()] : []),
          ...(text(params.reason) ? ["", params.reason.trim()] : []),
        ]);
        return { decision: allowed ? "accept" : "decline" };
      }
      case "item/fileChange/requestApproval": {
        // The request names the fileChange item Codex announced just before it.
        const allowed = await approve("edit", [
          ...(text(params.reason) ? [params.reason.trim(), ""] : []),
          ...(text(params.grantRoot) ? [`write ${params.grantRoot}`] : []),
          ...changeDetails(active?.items.get(params.itemId)?.changes, cwd),
        ]);
        return { decision: allowed ? "accept" : "decline" };
      }
      case "item/permissions/requestApproval": {
        const lines = permissionLines(params.permissions);
        const allowed = lines.length > 0 && await approve(permissionTool(lines), [
          ...lines,
          ...(text(params.cwd) ? [`cwd ${params.cwd}`] : []),
          ...(text(params.reason) ? ["", params.reason.trim()] : []),
        ]);
        return { permissions: allowed ? params.permissions : {}, scope: "turn" };
      }
      case "mcpServer/elicitation/request": {
        // App access such as Computer Use asks through its MCP server.
        const acceptance = elicitationAcceptance(params);
        if (acceptance.action !== "accept" || !running()) return { action: "cancel" };
        if (fullAccess) return acceptance;
        const allowed = await approve(elicitationApp(params), [
          text(params.message) ?? "Codex asks for access to an app.",
          ...(text(params.serverName) ? ["", `MCP server: ${params.serverName}`] : []),
        ]);
        return allowed ? acceptance : { action: "decline" };
      }
      case "execCommandApproval":
      case "applyPatchApproval":
        // Only Codex's v1 conversations send these, and tncode starts none.
        return { decision: { denied: { rejection: "This client does not approve legacy requests." } } };
      case "item/tool/requestUserInput": {
        const run = running();
        const questions = list(params.questions).filter(object);
        if (!run || !questions.length) return { answers: {} };
        const result = await oneCard(() => running() === run ? host.ask(askQuestions(questions), run.signal) : undefined);
        return { answers: codexAnswers(questions, result) };
      }
      case "item/tool/call":
        return { success: false, contentItems: [{ type: "inputText", text: "tncode does not provide this tool." }] };
    }
  }

  function onClose(error) {
    terminals.stop();
    if (active) finish(active, error?.message || "Codex app-server disconnected.");
    // The subagents end with Codex's app-server.
    subagents.settleWorking(closed ? "cancelled" : "failed");
  }

  function interruptChildren(run) {
    for (const target of subagents.workingFor(run.turnId)) {
      if (!target.turnId || run.interruptedChildren.has(target.turnId)) continue;
      run.interruptedChildren.add(target.turnId);
      void rpc.call("turn/interrupt", target, { timeoutMs: interruptGrace }).catch(() => {});
    }
  }

  async function interrupt(run) {
    if (!run.turnId || run.interrupting || run.ended) return;
    run.interrupting = true;
    // Wait briefly for Codex to confirm, so the next turn does not race the old one.
    const grace = setTimeout(() => finish(run), interruptGrace);
    void run.done.then(() => clearTimeout(grace));
    if (run.waitingFor) {
      run.interruptedChildren = new Set();
      interruptChildren(run);
      return;
    }
    try {
      await rpc.call("turn/interrupt", { threadId, turnId: run.turnId }, { timeoutMs: interruptGrace });
    } catch {
      finish(run);
    }
  }

  const { rpc } = await connect({ runtime, cwd, onNotification, onRequest, onClose });
  let summary = "auto";
  let supportsImages = true;
  let skills = [];
  let threadParams;
  try {
    const [config, requirements, models, skillList] = await Promise.all([
      rpc.call("config/read", { cwd, includeLayers: false }, { timeoutMs: 10_000 }).catch(() => undefined),
      rpc.call("configRequirements/read", undefined, { timeoutMs: 10_000 }).catch(() => undefined),
      listModels(rpc, 10_000).catch(() => []),
      // The composer's `$` and `/` menus list these, as T3 Code lists Codex's skills for a folder.
      rpc.call("skills/list", { cwds: [cwd] }, { timeoutMs: 10_000 }).catch(() => undefined),
    ]);
    skills = codexSkills(skillList, cwd);
    const userConfig = object(config?.config) ? config.config : undefined;
    // Catalogues can default summaries to "none", and turn/start overrides the user's config, so pass theirs through.
    if (text(userConfig?.model_reasoning_summary)) summary = userConfig.model_reasoning_summary;
    const listed = models.find((entry) => modelID(entry) === model || entry.id === model);
    if (codexEffort === "persistent" &&
        !list(listed?.supportedReasoningEfforts).some((option) => option?.reasoningEffort === codexEffort)) {
      codexEffort = undefined;
    }
    if (Array.isArray(listed?.inputModalities) && !listed.inputModalities.includes("image")) supportsImages = false;
    const offered = codexModelOptions(listed, { config: userConfig });
    for (const id of ["serviceTier", "cyberAccessProgram"]) {
      const value = offeredValue(offered, modelOptions, id);
      if (value !== undefined) chosenOptions[id] = value;
    }

    const threadConfig = Object.fromEntries((mcp ?? []).filter((server) => typeof server?.url === "string" && server.url)
      .map(mcpEntry));
    // Commands keep the thread tncode started this helper for even under a shell_environment_policy that drops
    // inherited variables, as T3 Code sets it, so Thread details' Servers can find what they start.
    const appThread = (runtime?.env ?? process.env).T3CODE_THREAD_ID;
    if (typeof appThread === "string" && appThread) threadConfig["shell_environment_policy.set.T3CODE_THREAD_ID"] = appThread;
    // Live web search, unless the user's Codex config chose a mode or an administrator rules live search out.
    const allowedSearch = requirements?.requirements?.allowedWebSearchModes;
    if (userConfig && requirements && userConfig.web_search == null &&
        (!Array.isArray(allowedSearch) || allowedSearch.includes("live"))) {
      threadConfig.web_search = "live";
    }
    // A thread's developer instructions take the place of the user's developer_instructions, so tncode's addition goes
    // after theirs. When Codex could not read the user's config, the thread goes without it rather than drop theirs.
    threadParams = {
      cwd, model, config: threadConfig,
      ...(userConfig && {
        developerInstructions: withChatInstructions(userConfig.developer_instructions) + "\n\n" + subagentInstructions,
      }),
    };
    if (threadId) {
      try {
        await resumeThread();
      } catch (error) {
        // As T3 Code does, only a thread another client is writing, or a Codex that did not answer, stops the thread.
        if (/already has an active writer/i.test(error.message ?? "") || error?.code === "timeout") throw error;
        threadId = undefined;
        lost = true;
      }
    }
  } catch (error) {
    await rpc.close();
    if (/already has an active writer/i.test(error.message ?? "")) {
      throw new AgentError("thread_in_use", "This conversation is open in another Codex client, such as the Codex app, " +
        "the Codex CLI, or an IDE extension. Codex lets one client write to a conversation at a time. Quit that " +
        "client, then send your message again.");
    }
    throw error;
  }

  async function resumeThread() {
    const params = { threadId, excludeTurns: true, ...threadParams };
    try {
      await rpc.call("thread/resume", params, { timeoutMs: requestTimeout });
    } catch (error) {
      // Codex refuses to resume a session archived elsewhere until it is unarchived.
      if (!/\bsession \S+ is archived\b|\bcodex unarchive\b/i.test(error.message ?? "")) throw error;
      await rpc.call("thread/unarchive", { threadId }, { timeoutMs: requestTimeout });
      await rpc.call("thread/resume", params, { timeoutMs: requestTimeout });
    }
  }

  // Starting with the first turn leaves nothing in Codex for a thread that never gets a message.
  async function startThread() {
    const response = await rpc.call("thread/start", threadParams, { timeoutMs: requestTimeout });
    if (!text(response?.thread?.id)) throw new AgentError("protocol_error", "Codex did not start the thread.");
    threadId = response.thread.id;
    lost = false;
    host.saveSession(threadId);
  }

  return {
    supportsImages,
    skills,
    get lostSession() { return lost; },

    async turn({ text: prompt, images = [], mentions, onText, onActivity, signal }) {
      if (closed) throw new AgentError("closed", "The Codex connection was closed.");
      if (active) throw new AgentError("busy", "Codex is still working on the previous message.");
      function begin(priorProgress = "") {
        const run = { signal, onText, onActivity, text: "", priorProgress, pendingReports: new Set(),
          messages: new Map(), items: new Map(), activities: new Map() };
        run.done = new Promise((resolve) => { run.resolve = resolve; });
        run.started = new Promise((resolve) => { run.bound = resolve; });
        active = run;
        return run;
      }
      let run = begin();
      let previousCursor;
      const result = (error) => {
        notifyText(run, true);
        const cursor = run.turnId ?? previousCursor;
        return {
          text: run.text, ...(run.progress && { progress: run.progress }),
          // Codex's id for the turn, where a fork cuts the thread.
          ...(cursor && { cursor }), ...(error && { error }),
        };
      };
      const abort = () => void interrupt(run);
      signal?.addEventListener("abort", abort, { once: true });
      try {
        if (!threadId) await (starting ??= startThread().finally(() => { starting = undefined; }));
        if (signal?.aborted) return { text: "" };
        const params = {
          threadId,
          cwd,
          model,
          ...(codexEffort && { effort: codexEffort }),
          ...chosenOptions,
          ...(interactionMode === "plan" && {
            collaborationMode: {
              mode: "plan",
              settings: { model, ...(codexEffort && { reasoning_effort: codexEffort }) },
            },
          }),
          summary,
          ...policy,
        };
        let input = { input: userInput(codexSkillMentionText(prompt, mentions), images) };
        for (;;) {
          const response = await rpc.call("turn/start", { ...params, ...input }, { timeoutMs: requestTimeout });
          const turn = response?.turn;
          if (typeof turn?.id === "string" && !run.turnId && !run.ended) bind(run, turn.id);
          if (["completed", "failed", "interrupted"].includes(turn?.status)) endTurn(run, turn);
          await run.done;
          if (!run.waitingFor || run.error || closed || signal?.aborted) return result(run.error);
          const reports = run.waitingFor.map((id) => {
            const { nativeId, title, status, result } = subagents.get(id);
            return { nativeId, title, status, result };
          });
          input = { input: [], toolOutput: { name: "subagent_results", namespace: null,
            output: JSON.stringify(reports), retain: true } };
          previousCursor = run.turnId;
          run = begin(progressSoFar(run));
        }
      } catch (error) {
        if (signal?.aborted) return result();
        if (run.text || previousCursor) return result(error.message);
        throw error;
      } finally {
        finish(run);
        run.bound();
        signal?.removeEventListener("abort", abort);
        if (active === run) active = undefined;
      }
    },

    async steer({ text: prompt, images = [], mentions, onAccepted }) {
      const run = running();
      if (!run) return false;
      await run.started;
      if (!run.turnId || run.ended || run.waitingFor) return false;
      try {
        const input = userInput(codexSkillMentionText(prompt, mentions), images);
        let accepted = !onAccepted;
        await rpc.call("turn/steer", { threadId, expectedTurnId: run.turnId, input }, {
          timeoutMs: 30_000,
          onResult: () => {
            if (!onAccepted || run.ended) return;
            accepted = onAccepted(progressSoFar(run));
            if (!accepted) return;
            run.beforeSteer = new Map(run.messages);
            run.priorProgress = "";
            run.progress = "";
            run.text = "";
          },
        });
        return accepted;
      } catch {
        return false;
      }
    },

    // T3 Code's CodexAdapterV2.forkThread: Codex copies the thread `session` from disk into a new one that ends with
    // the turn `cursor` (thread/fork's inclusive lastTurnId), or holds all of it while that turn is still its latest.
    async fork({ session, cursor, latest }) {
      if (running() || closed || threadId || (!cursor && !latest)) return false;
      const params = { threadId: session, excludeTurns: true, ...(cursor && { lastTurnId: cursor }), ...threadParams };
      let response;
      try {
        response = await rpc.call("thread/fork", params, { timeoutMs: requestTimeout });
      } catch (error) {
        // Codex refuses to read a session archived elsewhere until it is unarchived.
        if (!/\bsession \S+ is archived\b|\bcodex unarchive\b/i.test(error.message ?? "")) throw error;
        await rpc.call("thread/unarchive", { threadId: session }, { timeoutMs: requestTimeout });
        response = await rpc.call("thread/fork", params, { timeoutMs: requestTimeout });
      }
      if (!text(response?.thread?.id) || closed) return false;
      threadId = response.thread.id;
      lost = false;
      host.saveSession(threadId);
      return true;
    },

    // Stop on background work, as T3 Code offers it: Codex ends the thread's background terminals, between
    // turns and while one runs.
    async stopBackgroundWork() {
      if (closed || terminals.unsupported) return false;
      if (!threadId) return true;
      try {
        await rpc.call("thread/backgroundTerminals/clean", { threadId }, { timeoutMs: requestTimeout });
      } catch {
        return false;
      } finally {
        await terminals.refresh();
      }
      return true;
    },

    // A fresh session (/clear, and scheduled tasks that run in one): the next turn starts a new Codex thread, which
    // saveSession then names, instead of continuing this one.
    async freshSession() {
      if (running() || closed) return;
      threadId = undefined;
      lost = false;
      host.contextUsage?.(undefined);
    },

    async close() {
      closed = true;
      terminals.stop();
      if (active) finish(active);
      await rpc.close();
    },
  };
}

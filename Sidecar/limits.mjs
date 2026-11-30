// Reads subscription limits for saved Pi sign-ins. A single-use helper: it takes one request on stdin,
// writes one `limits` line per provider and a final `done` line, then exits.
//
// None of these endpoints are public APIs. They are the ones the providers' own clients read
// (Claude Code's /usage, Codex's rate limits, Copilot's quota panel), so their shapes can change.
import { existsSync } from "node:fs";
import { isAbsolute, join } from "node:path";
import { createInterface } from "node:readline";

const SESSION_MINUTES = 5 * 60;
const WEEK_MINUTES = 7 * 24 * 60;
const MONTH_MINUTES = 30 * 24 * 60;
const REQUEST_TIMEOUT = 15_000;

const endpoints = {
  anthropic: "https://api.anthropic.com/api/oauth/usage",
  codex: "https://chatgpt.com/backend-api/wham/usage",
  copilot: (domain) => `https://api.${domain}/copilot_internal/user`,
};

class LimitsError extends Error {
  constructor(code) {
    super(code);
    this.code = code;
  }
}

const providers = new Map([
  ["anthropic", {
    load: async () => (await import("@earendil-works/pi-ai/providers/anthropic")).anthropicProvider(),
    read: readClaude,
  }],
  ["openai-codex", {
    load: async () => (await import("@earendil-works/pi-ai/providers/openai-codex")).openaiCodexProvider(),
    read: readCodex,
  }],
  // Copilot's quota is read with the GitHub token, which Pi stores as the refresh token and never rotates.
  ["github-copilot", { read: readCopilot }],
]);

function percent(value) {
  const number = typeof value === "string" ? Number(value) : value;
  return typeof number === "number" && Number.isFinite(number) ? Math.max(0, Math.min(100, number)) : undefined;
}

function isoDate(value) {
  if (typeof value === "number" && Number.isFinite(value) && value > 0) return new Date(value * 1000).toISOString();
  if (typeof value !== "string" || !value) return undefined;
  const date = new Date(value);
  return Number.isNaN(date.getTime()) ? undefined : date.toISOString();
}

function window(id, kind, usedPercent, { resetsAt, windowMinutes, model } = {}) {
  return { id, kind, usedPercent, ...(resetsAt && { resetsAt }), ...(windowMinutes && { windowMinutes }), ...(model && { model }) };
}

/** Claude reports 0–100 utilization for its 5-hour and weekly windows, plus weekly allowances for some models. */
function claudeWindows(data) {
  const windows = [];
  const fixed = [["five_hour", "session", SESSION_MINUTES], ["seven_day", "weekly", WEEK_MINUTES]];
  for (const [key, kind, windowMinutes] of fixed) {
    const used = percent(data?.[key]?.utilization);
    if (used !== undefined) windows.push(window(key, kind, used, { resetsAt: isoDate(data[key].resets_at), windowMinutes }));
  }
  for (const [key, model] of [["seven_day_opus", "Opus"], ["seven_day_sonnet", "Sonnet"]]) {
    const used = percent(data?.[key]?.utilization);
    if (used !== undefined) {
      windows.push(window(key, "weekly", used, { resetsAt: isoDate(data[key].resets_at), windowMinutes: WEEK_MINUTES, model }));
    }
  }
  return windows;
}

/** ChatGPT's primary and secondary windows are positions. Their length says which is the 5-hour, weekly or monthly one. */
function codexWindows(data) {
  const limits = data?.rate_limit;
  const monthlyPlan = data?.plan_type === "free" || data?.plan_type === "go";
  const windows = [];
  for (const [id, fallback] of [["primary", monthlyPlan ? MONTH_MINUTES : SESSION_MINUTES], ["secondary", WEEK_MINUTES]]) {
    const entry = limits?.[`${id}_window`];
    const used = percent(entry?.used_percent);
    if (used === undefined) continue;
    const seconds = entry.limit_window_seconds;
    const windowMinutes = typeof seconds === "number" && seconds > 0 ? Math.round(seconds / 60) : fallback;
    const kind = windowMinutes >= MONTH_MINUTES ? "monthly" : windowMinutes >= WEEK_MINUTES ? "weekly" : "session";
    const resetsAt = isoDate(entry.reset_at) ??
      (typeof entry.reset_after_seconds === "number" ? new Date(Date.now() + entry.reset_after_seconds * 1000).toISOString() : undefined);
    windows.push(window(id, kind, used, { resetsAt, windowMinutes }));
  }
  return windows;
}

/** Copilot reports monthly premium requests, and chat for plans that limit it, as a share remaining. */
function copilotWindows(data) {
  const windows = [];
  const resetsAt = isoDate(data?.quota_reset_date_utc ?? data?.quota_reset_date);
  for (const [key, id] of [["premium_interactions", "premium"], ["chat", "chat"]]) {
    const snapshot = data?.quota_snapshots?.[key];
    const remaining = percent(snapshot?.percent_remaining);
    if (!snapshot || snapshot.unlimited === true || remaining === undefined) continue;
    windows.push(window(id, "monthly", 100 - remaining, { resetsAt }));
  }
  return windows;
}

function plan(value) {
  return typeof value === "string" && /^[\w .+-]{1,40}$/.test(value) ? value : undefined;
}

async function getJSON(url, headers, signal) {
  let response;
  try {
    response = await fetch(url, {
      headers: { accept: "application/json", ...headers },
      signal: AbortSignal.any([signal, AbortSignal.timeout(REQUEST_TIMEOUT)]),
    });
  } catch {
    throw new LimitsError("unavailable");
  }
  if (response.status === 401 || response.status === 403) throw new LimitsError("sign_in_again");
  if (!response.ok) throw new LimitsError("unavailable");
  try { return await response.json(); }
  catch { throw new LimitsError("unavailable"); }
}

async function readClaude(credential, signal) {
  const data = await getJSON(endpoints.anthropic, {
    authorization: `Bearer ${credential.access}`,
    "anthropic-beta": "oauth-2025-04-20",
  }, signal);
  return { windows: claudeWindows(data) };
}

async function readCodex(credential, signal) {
  if (typeof credential.accountId !== "string" || !credential.accountId) throw new LimitsError("sign_in_again");
  const data = await getJSON(endpoints.codex, {
    authorization: `Bearer ${credential.access}`,
    "chatgpt-account-id": credential.accountId,
    originator: "pi",
  }, signal);
  return { plan: plan(data?.plan_type), windows: codexWindows(data) };
}

async function readCopilot(credential, signal) {
  let domain = "github.com";
  if (typeof credential.enterpriseUrl === "string" && credential.enterpriseUrl) {
    try {
      const url = new URL(credential.enterpriseUrl.includes("://") ? credential.enterpriseUrl : `https://${credential.enterpriseUrl}`);
      domain = url.hostname;
    } catch {
      throw new LimitsError("unavailable");
    }
  }
  const data = await getJSON(endpoints.copilot(domain), {
    authorization: `token ${credential.refresh}`,
    "User-Agent": "GitHubCopilotChat/0.35.0",
    "Editor-Version": "vscode/1.107.0",
    "Editor-Plugin-Version": "copilot-chat/0.35.0",
  }, signal);
  return { plan: plan(data?.copilot_plan), windows: copilotWindows(data) };
}

function usable(entry) {
  return entry?.type === "oauth" && typeof entry.access === "string" && entry.access &&
    typeof entry.refresh === "string" && entry.refresh && Number.isFinite(entry.expires) ? entry : undefined;
}

function parse(contents) {
  const data = JSON.parse(contents?.replace(/^﻿/, "") || "{}");
  if (!data || typeof data !== "object" || Array.isArray(data)) throw new LimitsError("unavailable");
  return data;
}

async function savedCredential(id, entry, store, signal) {
  return store.withLockAsync(async (contents) => {
    let data;
    try { data = parse(contents); }
    catch { throw new LimitsError("unavailable"); }
    const current = usable(data[id]);
    if (!current) throw new LimitsError("signed_out");
    if (!entry.load || current.expires > Date.now() + 60_000) return { result: current };
    // Refresh as Pi does, under the same lock, so Pi and the workspace keep one rotating refresh token.
    const oauth = (await entry.load()).auth?.oauth;
    const updated = await oauth?.refresh(current, signal).catch(() => undefined);
    const next = usable(updated);
    if (!next) throw new LimitsError("sign_in_again");
    return { result: next, next: JSON.stringify({ ...data, [id]: next }, null, 2) };
  });
}

function failure(provider, error) {
  return { provider, error: error instanceof LimitsError ? error.code : "unavailable" };
}

async function readAll(requested, store, signal) {
  // Take each saved sign-in in turn: the file lock is not reentrant within one process.
  const credentials = [];
  for (const id of requested) {
    const entry = providers.get(id);
    try {
      if (!entry) throw new LimitsError("unavailable");
      credentials.push({ id, entry, credential: await savedCredential(id, entry, store, signal) });
    } catch (error) {
      credentials.push({ id, result: failure(id, error) });
    }
  }
  return Promise.all(credentials.map(async ({ id, entry, credential, result }) => {
    if (result) return result;
    try { return { provider: id, ...await entry.read(credential, signal) }; }
    catch (error) { return failure(id, error); }
  }));
}

async function main() {
  const controller = new AbortController();
  const { signal } = controller;
  for (const name of ["SIGTERM", "SIGINT"]) process.on(name, () => controller.abort());
  const emit = (event) => process.stdout.write(JSON.stringify(event) + "\n");
  const input = createInterface({ input: process.stdin, crlfDelay: Infinity });
  let request;
  for await (const line of input) {
    try { request = JSON.parse(line); } catch {}
    break;
  }
  input.close();
  const requested = request?.type === "limits" && Array.isArray(request.providers)
    ? [...new Set(request.providers.filter((id) => typeof id === "string"))] : undefined;
  const loginDir = process.env.TNCODE_LOGIN_DIR;
  const authPath = loginDir && isAbsolute(loginDir) ? join(loginDir, "auth.json") : undefined;
  if (!requested) {
    emit({ type: "done", error: "invalid_request" });
  } else if (!authPath || !existsSync(authPath)) {
    for (const provider of requested) emit({ type: "limits", provider, error: "signed_out" });
    emit({ type: "done" });
  } else {
    // Pi 1.6.1 keeps its file backend internal to the coding-agent package.
    const sdk = import.meta.resolve("@earendil-works/pi-coding-agent");
    const { FileAuthStorageBackend } = await import(new URL("./core/auth-storage.js", sdk));
    const store = new FileAuthStorageBackend(authPath);
    for (const result of await readAll(requested, store, signal)) emit({ type: "limits", ...result });
    emit({ type: "done" });
  }
  process.stdout.end(() => process.exit(0));
}

await main();

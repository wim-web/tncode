// Reads a provider's limits endpoint, and stays away from it for as long as a 429 asks.
//
// Every read starts a new helper process, so the wait is kept on disk, per endpoint and credential, in the temporary
// folder. The next read after a restart and other copies of the app (a Dev build) wait too.
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const REQUEST_TIMEOUT = 15_000;
// Claude Code's own wait after a 429 on its /usage endpoint: Retry-After, else 5 minutes, at most an hour.
const DEFAULT_WAIT = 5 * 60;
const LONGEST_WAIT = 60 * 60;

export class LimitsError extends Error {
  constructor(code, retryAfter) {
    super(code);
    this.code = code;
    if (retryAfter !== undefined) this.retryAfter = retryAfter;
  }
}

/** A failed read as a limits event reports it: `rate_limited` carries the seconds left until the endpoint is asked again. */
export function limitsFailure(error) {
  if (!(error instanceof LimitsError)) return { error: "unavailable" };
  return { error: error.code, ...(error.retryAfter !== undefined && { retryAfter: error.retryAfter }) };
}

function waitFile(directory, url, authorization) {
  return join(directory, createHash("sha256").update(url).update("\0").update(authorization).digest("hex").slice(0, 32));
}

function savedWait(file) {
  try {
    const until = Number(readFileSync(file, "utf8"));
    return Number.isFinite(until) ? until : undefined;
  } catch {
    return undefined;
  }
}

/** Retry-After in seconds or as an HTTP date. */
export function waitSeconds(header, now) {
  const text = header?.trim() ?? "";
  const seconds = /^\d+$/.test(text) ? Number(text) : Math.ceil((Date.parse(text) - now) / 1000);
  return Number.isFinite(seconds) && seconds > 0 ? Math.min(seconds, LONGEST_WAIT) : DEFAULT_WAIT;
}

export async function getJSON(url, headers, signal, {
  directory = join(tmpdir(), "tncode-limits"), now = Date.now, fetch = globalThis.fetch,
} = {}) {
  const file = waitFile(directory, url, headers.authorization ?? "");
  const until = savedWait(file);
  if (until !== undefined) {
    const left = Math.ceil((until - now()) / 1000);
    if (left > 0) throw new LimitsError("rate_limited", Math.min(left, LONGEST_WAIT));
  }
  let response;
  try {
    response = await fetch(url, {
      headers: { accept: "application/json", ...headers },
      signal: AbortSignal.any([signal, AbortSignal.timeout(REQUEST_TIMEOUT)].filter(Boolean)),
    });
  } catch {
    throw new LimitsError("unavailable");
  }
  if (response.status === 429) {
    const seconds = waitSeconds(response.headers.get("retry-after"), now());
    try {
      mkdirSync(directory, { recursive: true, mode: 0o700 });
      writeFileSync(file, String(now() + seconds * 1000), { mode: 0o600 });
    } catch { /* The wait still shows; the next read asks again. */ }
    throw new LimitsError("rate_limited", seconds);
  }
  if (until !== undefined) {
    try { rmSync(file, { force: true }); } catch { /* An ended wait reads as no wait. */ }
  }
  if (response.status === 401 || response.status === 403) throw new LimitsError("sign_in_again");
  if (!response.ok) throw new LimitsError("unavailable");
  try { return await response.json(); }
  catch { throw new LimitsError("unavailable"); }
}

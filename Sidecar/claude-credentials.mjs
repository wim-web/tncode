// The claude.ai sign-in Claude Code saved for a config folder: in the login keychain on macOS, else in the folder's
// .credentials.json. Read only; Claude Code renews it.
import { execFile } from "node:child_process";
import { createHash } from "node:crypto";
import { readFile } from "node:fs/promises";
import { homedir, userInfo } from "node:os";
import { join } from "node:path";

const SERVICE = "Claude Code-credentials";

/**
 * The keychain item's service. Claude Code names it after the config folder it was given, so a folder other than
 * ~/.claude keeps its own sign-in.
 */
export function claudeKeychainService(env) {
  const folder = env.CLAUDE_SECURESTORAGE_CONFIG_DIR || env.CLAUDE_CONFIG_DIR;
  if (!folder) return SERVICE;
  return `${SERVICE}-${createHash("sha256").update(folder.normalize("NFC")).digest("hex").slice(0, 8)}`;
}

function findPassword(service, account) {
  return new Promise((resolve) => {
    execFile("/usr/bin/security", ["find-generic-password", "-a", account, "-s", service, "-w"],
      { encoding: "utf8", timeout: 10_000 }, (error, stdout) => resolve(error ? undefined : stdout.trim()));
  });
}

/** `{ access, plan?, scopes? }`, or undefined without a saved claude.ai sign-in. */
export function parseClaudeCredential(text) {
  let raw = text?.trim() ?? "";
  if (/^(?:[0-9a-f]{2})+$/i.test(raw)) raw = Buffer.from(raw, "hex").toString("utf8");
  let oauth;
  try { oauth = JSON.parse(raw)?.claudeAiOauth; } catch { return undefined; }
  const access = oauth?.accessToken;
  if (typeof access !== "string" || !access || /[\r\n]/.test(access)) return undefined;
  return {
    access,
    ...(typeof oauth.subscriptionType === "string" && oauth.subscriptionType && { plan: oauth.subscriptionType }),
    ...(Array.isArray(oauth.scopes) && { scopes: oauth.scopes.filter((scope) => typeof scope === "string") }),
  };
}

export async function readClaudeCredential(env, {
  platform = process.platform, keychain = findPassword, account = userInfo().username,
} = {}) {
  if (platform === "darwin") {
    const saved = parseClaudeCredential(await keychain(claudeKeychainService(env), account));
    if (saved) return saved;
  }
  const folder = env.CLAUDE_SECURESTORAGE_CONFIG_DIR || env.CLAUDE_CONFIG_DIR || join(env.HOME || homedir(), ".claude");
  try {
    return parseClaudeCredential(await readFile(join(folder, ".credentials.json"), "utf8"));
  } catch {
    return undefined;
  }
}

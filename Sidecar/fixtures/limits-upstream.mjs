// Stands in for the providers' limits endpoints and Claude's token refresh when preloaded into limits.mjs.
import { appendFileSync } from "node:fs";
import { basename } from "node:path";

export const credentials = {
  claudeExpired: { type: "oauth", access: "claude-access-expired", refresh: "claude-refresh-ok", expires: Date.now() - 60_000 },
  claudeRevoked: { type: "oauth", access: "claude-access-expired", refresh: "claude-refresh-revoked", expires: Date.now() - 60_000 },
  claudeRotated: { access: "claude-access-rotated", refresh: "claude-refresh-rotated" },
  claudeLimited: { type: "oauth", access: "claude-access-limited", refresh: "claude-refresh-limited", expires: Date.now() + 3_600_000 },
  codex: { type: "oauth", access: "codex-access", refresh: "codex-refresh", expires: Date.now() + 3_600_000, accountId: "codex-account" },
  codexRejected: { type: "oauth", access: "codex-access-rejected", refresh: "codex-refresh", expires: Date.now() + 3_600_000, accountId: "codex-account" },
  copilot: { type: "oauth", access: "copilot-session", refresh: "github-token", expires: Date.now() - 60_000 },
};

export const resets = {
  claudeSession: "2026-12-01T05:00:00Z",
  claudeWeek: "2026-12-04T09:00:00.120Z",
  codexWeek: 1_796_520_984,
  copilot: "2027-01-01",
};

function install() {
  globalThis.WebSocket = undefined;
  const log = process.env.TNCODE_LIMITS_FIXTURE_LOG;
  const record = (name) => { if (log) appendFileSync(log, name + "\n"); };
  globalThis.fetch = async (input, init) => {
    const url = new URL(input instanceof Request ? input.url : input);
    const headers = new Headers(init?.headers);
    if (url.href === "https://platform.claude.com/v1/oauth/token") {
      const { refresh_token: token } = JSON.parse(init.body);
      record("claude-refresh");
      if (token !== credentials.claudeExpired.refresh) {
        return Response.json({ error: "invalid_grant", error_description: token }, { status: 400 });
      }
      return Response.json({ access_token: credentials.claudeRotated.access, refresh_token: credentials.claudeRotated.refresh, expires_in: 3600 });
    }
    if (url.href === "https://api.anthropic.com/api/oauth/usage") {
      record("claude");
      if (headers.get("authorization") === "Bearer " + credentials.claudeLimited.access) {
        return Response.json({ error: { type: "rate_limit_error", message: "Rate limited. Please try again later." } },
          { status: 429, headers: { "retry-after": "120" } });
      }
      if (headers.get("authorization") !== "Bearer " + credentials.claudeRotated.access ||
          headers.get("anthropic-beta") !== "oauth-2025-04-20") {
        return Response.json({ error: { message: "bad auth " + headers.get("authorization") } }, { status: 401 });
      }
      return Response.json({
        five_hour: { utilization: 28.4, resets_at: resets.claudeSession },
        seven_day: { utilization: 59, resets_at: resets.claudeWeek },
        seven_day_opus: { utilization: 12, resets_at: resets.claudeWeek },
        seven_day_sonnet: null,
        extra_usage: { is_enabled: false },
      });
    }
    if (url.href === "https://chatgpt.com/backend-api/wham/usage") {
      record("codex");
      if (headers.get("authorization") !== "Bearer " + credentials.codex.access) {
        return Response.json({ detail: "Token rejected: " + headers.get("authorization") }, { status: 401 });
      }
      if (headers.get("chatgpt-account-id") !== credentials.codex.accountId) return new Response("", { status: 400 });
      return Response.json({
        plan_type: "pro",
        rate_limit: {
          allowed: true, limit_reached: false,
          primary_window: { used_percent: 3, limit_window_seconds: 18_000, reset_after_seconds: 7_200, reset_at: null },
          secondary_window: { used_percent: 38, limit_window_seconds: 604_800, reset_after_seconds: 1, reset_at: resets.codexWeek },
        },
        credits: { has_credits: false, unlimited: false, balance: "0" },
      });
    }
    if (url.href === "https://api.github.com/copilot_internal/user") {
      record("copilot");
      if (headers.get("authorization") !== "token " + credentials.copilot.refresh) return new Response("", { status: 401 });
      return Response.json({
        copilot_plan: "individual",
        quota_reset_date: resets.copilot,
        quota_snapshots: {
          premium_interactions: { percent_remaining: 75.5, unlimited: false, entitlement: 300, remaining: 226 },
          chat: { percent_remaining: 100, unlimited: true },
          completions: { percent_remaining: 100, unlimited: true },
        },
      });
    }
    record("unexpected " + url.href);
    throw new Error("Unexpected fetch in the limits fixture.");
  };
}

if (process.argv[1] && basename(process.argv[1]) === "limits.mjs") install();

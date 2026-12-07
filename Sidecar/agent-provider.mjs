import { AgentError } from "./agent-exec.mjs";

const uuid = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;
export const isNamedClaude = (provider) => typeof provider === "string" && provider.length === 43 &&
  provider.startsWith("claude:") && uuid.test(provider.slice(7));

/** The adapter kind for a provider instance from the app. */
export function agentProviderKind(provider) {
  if (["codex", "claude", "copilot", "opencode"].includes(provider)) return provider;
  if (isNamedClaude(provider)) return "claude";
}

export function requireClaudeHome(provider, home) {
  if (isNamedClaude(provider) && (typeof home !== "string" || !home.trim())) {
    throw new AgentError("invalid_home", "Choose a CLAUDE_CONFIG_DIR path for this Claude account.");
  }
}

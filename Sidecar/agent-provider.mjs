import { AgentError } from "./agent-exec.mjs";

const uuid = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;
const named = (provider, prefix) => typeof provider === "string" && provider.length === prefix.length + 36 &&
  provider.startsWith(prefix) && uuid.test(provider.slice(prefix.length));
export const isNamedClaude = (provider) => named(provider, "claude:");
export const isNamedCodex = (provider) => named(provider, "codex:");

/** The adapter kind for a provider instance from the app. */
export function agentProviderKind(provider) {
  if (["codex", "claude", "copilot", "opencode"].includes(provider)) return provider;
  if (isNamedClaude(provider)) return "claude";
  if (isNamedCodex(provider)) return "codex";
}

/** An account added beside the agent's own runs only with its own home folder, never the agent's default one. */
export function requireAccountHome(provider, home) {
  if (typeof home === "string" && home.trim()) return;
  if (isNamedClaude(provider)) {
    throw new AgentError("invalid_home", "Choose a CLAUDE_CONFIG_DIR path for this Claude account.");
  }
  if (isNamedCodex(provider)) {
    throw new AgentError("invalid_home", "Choose a CODEX_HOME path for this Codex account.");
  }
}

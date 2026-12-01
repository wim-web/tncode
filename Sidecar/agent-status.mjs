import { homedir } from "node:os";
import { createInterface } from "node:readline";
import { pathToFileURL } from "node:url";

// Checks the agents' own programs for Settings › Providers and the model pickers, as T3 Code's provider status
// checks do: whether each is installed, its version, whether it is signed in, and its models. Never sends a prompt.
// Reads one line {type:"status", agents:[{provider, binaryPath?, launchArgs?, home?}]}, writes one agentStatus line
// per agent as each finishes, then {type:"done"}.

const modules = {
  codex: "./codex-agent.mjs",
  claude: "./claude-agent.mjs",
  copilot: "./copilot-agent.mjs",
};
const timeoutMs = 45_000;

const write = process.stdout.write.bind(process.stdout);
process.stdout.write = process.stderr.write.bind(process.stderr);
const emit = (event) => write(JSON.stringify(event) + "\n");

const text = (value) => typeof value === "string" && value.trim() ? value.trim() : undefined;

function cleaned(result) {
  const models = Array.isArray(result?.models) ? result.models.flatMap((model) => {
    const id = text(model?.id);
    if (!id) return [];
    const efforts = Array.isArray(model.efforts) ? model.efforts.filter((effort) => typeof effort === "string") : undefined;
    return [{
      id,
      name: text(model.name) ?? id,
      ...(efforts?.length && { efforts }),
      ...(text(model.defaultEffort) && { defaultEffort: text(model.defaultEffort) }),
      ...(model.isDefault === true && { isDefault: true }),
    }];
  }) : [];
  return {
    installed: result?.installed === true,
    version: text(result?.version),
    auth: ["authenticated", "unauthenticated"].includes(result?.auth) ? result.auth : "unknown",
    authLabel: text(result?.authLabel),
    models,
    error: text(result?.error),
  };
}

async function check({ provider, binaryPath, launchArgs, home }) {
  const override = process.env.TNCODE_TEST_AGENT_STATUS;
  const module = await import(override ? pathToFileURL(override).href : modules[provider]);
  const runtime = { binaryPath: text(binaryPath), launchArgs: text(launchArgs), home: text(home), env: process.env };
  let timer;
  const timedOut = new Promise((resolve) => {
    timer = setTimeout(() => resolve({ installed: true, auth: "unknown", models: [],
      error: "The provider did not answer in time." }), timeoutMs);
  });
  try {
    return await Promise.race([module.status({ runtime, cwd: process.env.HOME || homedir(), provider }), timedOut]);
  } finally {
    clearTimeout(timer);
  }
}

const input = createInterface({ input: process.stdin, crlfDelay: Infinity });
input.once("line", async (line) => {
  let command;
  try { command = JSON.parse(line); } catch { /* handled below */ }
  const agents = command?.type === "status" && Array.isArray(command.agents)
    ? command.agents.filter((agent) => Object.hasOwn(modules, agent?.provider)) : [];
  await Promise.all(agents.map(async (agent) => {
    let result;
    try {
      result = cleaned(await check(agent));
    } catch (error) {
      result = cleaned({ installed: true, error: error?.message || "Could not check the provider." });
    }
    emit({ type: "agentStatus", provider: agent.provider, ...result });
  }));
  emit({ type: "done" });
  input.close();
  process.exit(0);
});

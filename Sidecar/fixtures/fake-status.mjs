// A stand-in for an adapter's status() in agent-status tests: each provider answers differently.
export async function status({ runtime, provider }) {
  if (provider === "codex") {
    return { installed: true, version: "1.2.3", auth: "authenticated", authLabel: "ChatGPT Pro",
      models: [{ id: "m1", name: "Model 1", efforts: ["low", "high", 7], isDefault: true }, { id: "" }],
      extra: "dropped", binaryPath: runtime.binaryPath };
  }
  if (provider === "claude") throw new Error("The probe crashed.");
  return new Promise(() => {});
}

// A stand-in agent adapter for agent-worker.test.mjs: it answers each prompt by its first word.
export async function open({ model, effort, permission, session, mcp, host }) {
  if (!session) host.saveSession("fake-session-1");
  host.notice("info", `opened ${model}`);
  let steered = [];
  return {
    supportsImages: true,
    async turn({ text, images, onText, onActivity, signal }) {
      const word = text.split(/\s/, 1)[0];
      if (word === "approve") {
        onActivity("bash");
        const approved = await host.approve({ tool: "bash", details: "echo hi" });
        return { text: approved ? "approved" : "declined" };
      }
      if (word === "ask") {
        const result = await host.ask([{ header: "Color", prompt: "Pick one", options: [{ label: "Red" }, { label: "Blue" }] }], signal);
        return { text: JSON.stringify(result) };
      }
      if (word === "wait") {
        onText("partial reply");
        await new Promise((resolve) => signal.addEventListener("abort", resolve, { once: true }));
        return { text: "partial reply" };
      }
      if (word === "steer") {
        await new Promise((resolve) => setTimeout(resolve, 300));
        return { text: "steered: " + steered.join(",") };
      }
      if (word === "fail") return { text: "", error: "The agent failed on purpose." };
      onActivity("read");
      onText("Hello");
      return {
        text: [model, permission, effort ?? "default", session ?? "new", `images=${images.length}`, mcp.name,
          mcp.url.startsWith("http://127.0.0.1:") ? "loopback" : "remote", text].join(" | "),
      };
    },
    async steer({ text }) {
      steered = [...steered, text];
      return true;
    },
    async close() {},
  };
}

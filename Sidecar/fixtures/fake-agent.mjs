// A stand-in agent adapter for agent-worker.test.mjs: it answers each prompt by its first word.
export async function open({ model, effort, permission, session, mcp, host }) {
  if (!session) host.saveSession("fake-session-1");
  host.notice("info", `opened ${model}`);
  let steered = [];
  return {
    supportsImages: true,
    // A model named gpt-skills lists skills the way the Claude and Codex adapters return them.
    skills: model === "gpt-skills" ? [
      { name: "review", shortDescription: "Review the diff", description: "Reviews every change.", scope: "repo",
        path: "/repo/.codex/skills/review/SKILL.md", enabled: true },
      { name: "deploy", description: "Ships it.", scope: "user", path: "/home/.claude/skills/deploy/SKILL.md" },
      { name: "off", description: "Turned off.", enabled: false },
      { name: "model-only", description: "Only Claude calls it.", userInvocable: false },
      { name: "Review", description: "Same name, other case." },
      { name: " ", description: "No name." },
    ] : undefined,
    async turn({ text, images, mentions, onText, onActivity, signal }) {
      const typed = mentions ? text.slice(mentions.from, mentions.to) : undefined;
      if (typed?.startsWith("mentions")) return { text: `typed=${typed}` };
      const word = text.split(/\s/, 1)[0];
      if (word === "phases") return { text: "Final reply", progress: "First update\n\nSecond update" };
      if (word === "stream") {
        for (const text of ["A", "AB", "ABC"]) onText(text);
        onActivity("read");
        for (const text of ["D", "DE", "DEF"]) onText(text);
        await host.ask([{ header: "Next", prompt: "Continue?", options: [{ label: "Yes" }] }], signal);
        for (const text of ["G", "GH", "GHI"]) onText(text);
        await new Promise((resolve) => signal.addEventListener("abort", resolve, { once: true }));
        onText("GHIJ");
        return { text: "GHIJ" };
      }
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
      if (word === "read-thread" || word === "read-pr") {
        const { McpClient, StreamableHttpTransport } = await import("@earendil-works/pi-mcp");
        const client = new McpClient({ name: "fake-agent", version: "1.0.0" });
        await client.connect(new StreamableHttpTransport({ url: mcp.url, headers: mcp.headers }));
        try {
          const result = word === "read-pr"
            ? await client.callTool("pull_request_read", { number: 42 }, { signal })
            : await client.callTool("read_thread", { threadId: text.split(/\s/)[1] }, { signal });
          return { text: result.content[0].text };
        } finally {
          await client.close();
        }
      }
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

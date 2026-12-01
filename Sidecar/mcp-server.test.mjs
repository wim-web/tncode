import assert from "node:assert/strict";
import { test } from "node:test";
import { McpClient, StreamableHttpTransport } from "@earendil-works/pi-mcp";
import { connectMcpTools } from "./mcp-bridge.mjs";
import { mcpServerName, startMcpServer, toolJSON } from "./mcp-server.mjs";

function fixture() {
  const calls = [];
  let release;
  const tools = [
    {
      name: "echo",
      title: "Echo",
      description: "Echo the text.",
      inputSchema: { type: "object", properties: { text: { type: "string", minLength: 1 } }, required: ["text"],
        additionalProperties: false },
      annotations: { readOnlyHint: true },
      async call(args) {
        calls.push(args);
        if (args.text === "fail") throw new Error("Echo failed on purpose.");
        return toolJSON({ text: args.text });
      },
    },
    {
      name: "wait",
      title: "Wait",
      description: "Wait until released or stopped.",
      inputSchema: { type: "object", properties: {}, additionalProperties: false },
      call: (_args, { signal }) => new Promise((resolve) => {
        release = () => resolve(toolJSON({ status: "released" }));
        signal.addEventListener("abort", () => {
          calls.push("aborted");
          resolve(toolJSON({ status: "cancelled" }));
        }, { once: true });
      }),
    },
  ];
  return { tools, calls, release: () => release() };
}

async function connect(config) {
  const client = new McpClient({ name: "another-agent", version: "1.0.0" });
  await client.connect(new StreamableHttpTransport({ url: config.url, headers: config.headers }));
  return client;
}

test("any MCP client lists and calls tncode's tools with the server's token", async (t) => {
  const { tools, calls } = fixture();
  const server = await startMcpServer({ tools });
  t.after(() => server.close());
  assert.match(server.config.url, /^http:\/\/127\.0\.0\.1:\d+\/mcp$/);
  const client = await connect(server.config);
  t.after(() => client.close());

  assert.equal(client.serverInfo.name, mcpServerName);
  assert.deepEqual((await client.listTools()).map(({ name, annotations }) => [name, annotations]),
    [["echo", { readOnlyHint: true }], ["wait", undefined]]);
  assert.deepEqual(await client.callTool("echo", { text: "hi" }), toolJSON({ text: "hi" }));

  // The server checks arguments against the schema itself, and a tool that throws ends as an error result.
  const invalid = await client.callTool("echo", { text: "" });
  assert.equal(invalid.isError, true);
  assert.match(invalid.content[0].text, /Validation failed for tool "echo"/);
  assert.deepEqual(await client.callTool("echo", { text: "fail" }),
    { content: [{ type: "text", text: "Echo failed on purpose." }], isError: true });
  await assert.rejects(client.callTool("missing", {}), /Unknown tool: missing/);
  assert.deepEqual(calls, [{ text: "hi" }, { text: "fail" }]);
});

test("requests without the token, from a page or off the endpoint are refused", async (t) => {
  const server = await startMcpServer({ tools: fixture().tools });
  t.after(() => server.close());
  const { url, headers } = server.config;
  const body = JSON.stringify({ jsonrpc: "2.0", id: 1, method: "ping" });
  const post = (target, extra) => fetch(target, {
    method: "POST", body, headers: { "content-type": "application/json", accept: "application/json", ...extra },
  });
  assert.equal((await post(url, {})).status, 401);
  assert.equal((await post(url, { authorization: "Bearer wrong" })).status, 401);
  assert.equal((await post(url, { ...headers, origin: "https://example.com" })).status, 403);
  assert.equal((await post(new URL("/other", url), headers)).status, 404);
  assert.equal((await fetch(url, { headers })).status, 405);
  assert.equal((await post(url, { ...headers, "mcp-protocol-version": "1999-01-01" })).status, 400);
  const pong = await post(url, headers);
  assert.equal(pong.status, 200);
  assert.deepEqual(await pong.json(), { jsonrpc: "2.0", id: 1, result: {} });
});

test("a call answers on an event stream, and a client that gives up stops the tool", async (t) => {
  const { tools, calls, release } = fixture();
  const server = await startMcpServer({ tools });
  t.after(() => server.close());
  const { url, headers } = server.config;

  // Headers arrive at once, so a client never times out waiting for a card the user has not answered yet.
  const response = await fetch(url, {
    method: "POST",
    headers: { ...headers, "content-type": "application/json", accept: "application/json, text/event-stream" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 7, method: "tools/call", params: { name: "wait", arguments: {} } }),
  });
  assert.equal(response.headers.get("content-type"), "text/event-stream");
  release();
  const event = (await response.text()).trim().split("\n").at(-1);
  assert.deepEqual(JSON.parse(event.slice("data: ".length)),
    { jsonrpc: "2.0", id: 7, result: toolJSON({ status: "released" }) });

  const client = await connect(server.config);
  t.after(() => client.close());
  const controller = new AbortController();
  const waiting = client.callTool("wait", {}, { signal: controller.signal, timeoutMs: 0 });
  await new Promise((resolve) => setTimeout(resolve, 50));
  controller.abort();
  await assert.rejects(waiting);
  for (let tries = 0; tries < 50 && !calls.includes("aborted"); tries += 1) {
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  assert.deepEqual(calls, ["aborted"]);
});

test("Pi gets the server's tools under Pi's MCP names", async (t) => {
  const { tools } = fixture();
  const server = await startMcpServer({ tools });
  t.after(() => server.close());
  const bridge = await connectMcpTools({ server: mcpServerName, config: server.config });
  t.after(() => bridge.close());
  const [echo, wait] = bridge.tools;
  assert.deepEqual([echo.name, echo.label, echo.executionMode, echo.annotations],
    ["mcp__tncode__echo", "Echo", undefined, { readOnlyHint: true }]);
  assert.deepEqual([wait.name, wait.executionMode], ["mcp__tncode__wait", "sequential"]);
  assert.deepEqual(await echo.execute("call", { text: "hi" }), {
    content: [{ type: "text", text: JSON.stringify({ text: "hi" }) }],
    details: { server: mcpServerName, tool: "echo" },
  });
  assert.deepEqual(await echo.execute("call", { text: "fail" }), {
    content: [{ type: "text", text: "Echo failed on purpose." }],
    details: { server: mcpServerName, tool: "echo" },
    isError: true,
  });
});

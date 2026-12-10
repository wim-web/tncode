import {
  createMcpToolName,
  McpClient,
  normalizeMcpInputSchema,
  StreamableHttpTransport,
  toMcpModelContent,
} from "@earendil-works/pi-mcp";

// Pi's side of an MCP server, like T3 Code's Pi bridge to its t3-code server: the server's tools become Pi tools
// named `mcp__<server>__<tool>`, as Pi names MCP tools, and each call goes to the server.

const hints = ["readOnlyHint", "destructiveHint", "idempotentHint", "openWorldHint"];

/** Connects to `config` (an MCP server entry with `url` and `headers`) and returns its tools as Pi tools. */
export async function connectMcpTools({ server, config }) {
  const client = new McpClient({ name: "tncode-pi", version: "1.0.0" });
  try {
    await client.connect(new StreamableHttpTransport({ url: config.url, headers: config.headers, openGetStream: false }));
    const tools = await client.listTools();
    return {
      server, instructions: client.instructions,
      tools: tools.map((tool) => piTool(client, server, tool)),
      close: () => client.close(),
    };
  } catch (error) {
    await client.close().catch(() => {});
    throw error;
  }
}

function piTool(client, server, tool) {
  const annotations = Object.fromEntries(hints.flatMap((hint) =>
    typeof tool.annotations?.[hint] === "boolean" ? [[hint, tool.annotations[hint]]] : []));
  return {
    name: createMcpToolName(server, tool.name),
    label: tool.title ?? `${server}/${tool.name}`,
    description: tool.description?.trim() || tool.title || `MCP tool ${tool.name} from server ${server}`,
    parameters: normalizeMcpInputSchema(tool.inputSchema),
    ...(Object.keys(annotations).length && { annotations }),
    // A tool that changes something (request_secret hands over a file for a command) finishes before the next starts.
    ...(annotations.readOnlyHint !== true && { executionMode: "sequential" }),
    async execute(_toolCallID, params, signal) {
      // The server's tools keep their own limits: request_secret waits for the user and ends with the turn.
      const result = await client.callTool(tool.name, params ?? {}, { signal, timeoutMs: 0 });
      const content = await toMcpModelContent(server, result);
      if (result.isError && !content.some((block) => block.type === "text" && block.text)) {
        content.push({ type: "text", text: `MCP tool ${server}/${tool.name} returned an error` });
      }
      return { content, details: { server, tool: tool.name }, ...(result.isError && { isError: true }) };
    },
  };
}

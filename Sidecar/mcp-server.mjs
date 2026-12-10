import { randomBytes, timingSafeEqual } from "node:crypto";
import { createServer } from "node:http";
import { validateToolArguments } from "@earendil-works/pi-ai";

// tncode's own tools, served like T3 Code's t3-code MCP server: over streamable HTTP on loopback with a bearer token,
// so every agent reaches them the same way. Pi connects through mcp-bridge.mjs; an agent with its own MCP client
// (Codex, Claude Code) gets `config` as an MCP server entry.

export const mcpServerName = "tncode";
const protocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];
const maxBodyBytes = 1024 * 1024;
// A tool call answers on an event stream that comments keep alive: request_secret waits minutes for the user, longer
// than an HTTP client waits for headers or a quiet body.
const keepAliveMs = 15_000;
const path = "/mcp";

const errorCodes = { parse: -32700, invalidRequest: -32600, methodNotFound: -32601, invalidParams: -32602 };

/**
 * Starts the server, which introduces itself as `name`. Each tool is
 * `{ name, title, description, inputSchema, annotations?, call(args, { signal }) }`, where `call` returns an MCP
 * CallToolResult. Returns the entry agents connect with and `close()`.
 */
export async function startMcpServer({ tools, name = mcpServerName, version = "1.0.0", instructions }) {
  const byName = new Map(tools.map((tool) => [tool.name, tool]));
  const token = randomBytes(32).toString("base64url");
  const expected = Buffer.from(`Bearer ${token}`);
  const running = new Map();

  const authorized = (header) => {
    const given = Buffer.from(typeof header === "string" ? header : "");
    return given.length === expected.length && timingSafeEqual(given, expected);
  };

  const server = createServer((request, response) => {
    // Browsers send Origin; agents don't. Refusing it keeps pages from reaching the server through DNS rebinding.
    if (request.headers.origin !== undefined) return reply(response, 403);
    if (!authorized(request.headers.authorization)) {
      return reply(response, 401, undefined, { "www-authenticate": "Bearer" });
    }
    if (new URL(request.url ?? "/", "http://localhost").pathname !== path) return reply(response, 404);
    // No server-initiated stream and no sessions to end.
    if (request.method !== "POST") return reply(response, 405, undefined, { allow: "POST" });
    const version = request.headers["mcp-protocol-version"];
    if (version !== undefined && !protocolVersions.includes(version)) {
      return reply(response, 400, rpcError(null, errorCodes.invalidRequest, `Unsupported MCP-Protocol-Version: ${version}`));
    }
    readBody(request).then((body) => {
      if (body === undefined) return reply(response, 413);
      let message;
      try {
        message = JSON.parse(body);
      } catch {
        return reply(response, 400, rpcError(null, errorCodes.parse, "Parse error"));
      }
      handle(message, request, response);
    }, () => reply(response, 400));
  });

  function handle(message, request, response) {
    if (!message || typeof message !== "object" || Array.isArray(message) || message.jsonrpc !== "2.0") {
      return reply(response, 400, rpcError(null, errorCodes.invalidRequest, "Invalid request"));
    }
    const { id, method, params } = message;
    // Notifications and responses carry no reply.
    if (id === undefined || method === undefined) {
      if (method === "notifications/cancelled") running.get(params?.requestId)?.abort();
      return reply(response, 202);
    }
    if (typeof method !== "string" || (typeof id !== "string" && typeof id !== "number")) {
      return reply(response, 400, rpcError(null, errorCodes.invalidRequest, "Invalid request"));
    }
    switch (method) {
      case "initialize": {
        const requested = params?.protocolVersion;
        return reply(response, 200, rpcResult(id, {
          protocolVersion: protocolVersions.includes(requested) ? requested : protocolVersions[0],
          capabilities: { tools: {} },
          serverInfo: { name, version, ...(instructions && { description: instructions }) },
          ...(instructions && { instructions }),
        }));
      }
      case "ping":
        return reply(response, 200, rpcResult(id, {}));
      case "tools/list":
        return reply(response, 200, rpcResult(id, {
          tools: tools.map(({ name, title, description, inputSchema, annotations }) => ({
            name, title, description, inputSchema, ...(annotations && { annotations }),
          })),
        }));
      case "tools/call":
        return callTool(id, params, request, response);
      default:
        return reply(response, 200, rpcError(id, errorCodes.methodNotFound, `Method not found: ${method}`));
    }
  }

  function callTool(id, params, request, response) {
    const tool = typeof params?.name === "string" ? byName.get(params.name) : undefined;
    if (!tool) return reply(response, 200, rpcError(id, errorCodes.invalidParams, `Unknown tool: ${params?.name}`));
    if (running.has(id)) return reply(response, 200, rpcError(id, errorCodes.invalidRequest, `Request ${id} is already running`));
    const controller = new AbortController();
    running.set(id, controller);
    response.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache" });
    response.flushHeaders();
    const keepAlive = setInterval(() => response.write(": keep-alive\n\n"), keepAliveMs);
    // The client gave up: it closed the stream before the result.
    const closed = () => controller.abort();
    response.once("close", closed);
    run(tool, params.arguments ?? {}, controller.signal).then((result) => {
      running.delete(id);
      clearInterval(keepAlive);
      response.off("close", closed);
      if (response.writableEnded || response.destroyed) return;
      response.end(`event: message\ndata: ${JSON.stringify(rpcResult(id, result))}\n\n`);
    });
  }

  async function run(tool, args, signal) {
    let input;
    try {
      input = validateToolArguments({ name: tool.name, description: tool.description, parameters: tool.inputSchema },
        { type: "toolCall", id: "", name: tool.name, arguments: args });
    } catch (error) {
      return toolError(error.message);
    }
    try {
      return await tool.call(input, { signal });
    } catch (error) {
      return toolError(error?.message || `${tool.name} failed.`);
    }
  }

  await new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", () => {
      server.off("error", reject);
      resolve();
    });
  });
  const url = `http://127.0.0.1:${server.address().port}${path}`;

  return {
    /** The entry an agent's MCP settings take, under the server's name. */
    config: { name, type: "http", url, headers: { Authorization: `Bearer ${token}` } },
    close() {
      for (const controller of running.values()) controller.abort();
      server.closeAllConnections();
      server.close();
    },
  };
}

function readBody(request) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let size = 0;
    request.on("data", (chunk) => {
      size += chunk.length;
      if (size <= maxBodyBytes) chunks.push(chunk);
    });
    request.on("end", () => resolve(size > maxBodyBytes ? undefined : Buffer.concat(chunks).toString("utf8")));
    request.on("error", reject);
  });
}

function reply(response, status, body, headers = {}) {
  if (response.headersSent) return;
  if (body === undefined) {
    response.writeHead(status, headers).end();
  } else {
    response.writeHead(status, { ...headers, "content-type": "application/json" }).end(JSON.stringify(body));
  }
}

const rpcResult = (id, result) => ({ jsonrpc: "2.0", id, result });
const rpcError = (id, code, message) => ({ jsonrpc: "2.0", id, error: { code, message } });

/** A failed call, as the agent reads it. */
export function toolError(message) {
  return { content: [{ type: "text", text: message }], isError: true };
}

/** A call's JSON answer, as the agent reads it. */
export function toolJSON(value) {
  return { content: [{ type: "text", text: JSON.stringify(value) }] };
}

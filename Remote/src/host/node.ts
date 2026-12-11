import { once } from "node:events";
import { createServer, type IncomingMessage, type Server, type ServerResponse } from "node:http";
import { bodyLimit } from "./gate";

// Node's HTTP server in front of the gate, which speaks the web's Request and Response.

export function serve(respond: (request: Request) => Promise<Response>): Server {
  return createServer((incoming, outgoing) => {
    answer(incoming, outgoing, respond).catch(() => {
      if (outgoing.headersSent) outgoing.destroy();
      else outgoing.writeHead(500, { "content-type": "application/json" }).end('{"error":"server"}');
    });
  });
}

async function answer(incoming: IncomingMessage, outgoing: ServerResponse, respond: (request: Request) => Promise<Response>) {
  const gone = new AbortController();
  outgoing.on("close", () => {
    if (!outgoing.writableFinished) gone.abort();
  });
  const headers = new Headers();
  for (let index = 0; index + 1 < incoming.rawHeaders.length; index += 2) {
    headers.append(incoming.rawHeaders[index] ?? "", incoming.rawHeaders[index + 1] ?? "");
  }
  const hasBody = incoming.method !== "GET" && incoming.method !== "HEAD";
  const sent = hasBody ? body(incoming, bodyLimit((incoming.url ?? "/").split("?")[0] ?? "/")) : null;
  // Whatever of the request nobody read once it is answered is let go by, not kept.
  outgoing.on("finish", () => sent?.discard());
  let request: Request;
  try {
    request = new Request(new URL(incoming.url ?? "/", `http://${incoming.headers.host ?? "invalid"}`), {
      method: incoming.method, headers, signal: gone.signal,
      body: sent?.stream,
      // Node asks for it when a request's body is a stream.
      ...(hasBody ? { duplex: "half" } : {}),
    } as RequestInit);
  } catch {
    outgoing.writeHead(400, { "content-type": "application/json" }).end('{"error":"request"}');
    return;
  }
  const response = await respond(request);
  outgoing.statusCode = response.status;
  response.headers.forEach((value, name) => {
    if (name !== "set-cookie") outgoing.setHeader(name, value);
  });
  const cookies = response.headers.getSetCookie();
  if (cookies.length > 0) outgoing.setHeader("set-cookie", cookies);
  if (!response.body) {
    outgoing.end();
    return;
  }
  const reader = response.body.getReader();
  // A page that left takes its stream with it.
  outgoing.on("close", () => void reader.cancel().catch(() => {}));
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    if (outgoing.destroyed) return;
    if (!outgoing.write(value)) await once(outgoing, "drain");
  }
  outgoing.end();
}

/** How much of a body is read ahead of whoever takes it. */
const bodyReadAheadBytes = 256 * 1024;

/**
 * The request's body, cut off past what its address takes: a message, or a file. It is read from the connection
 * only as fast as it is taken, so a file is not held in memory while the disk catches up. `discard` lets the rest
 * go by unread, up to the same limit: a request that is turned away, or a file refused part-way, still gets its
 * answer, which a connection closed under the sender would lose.
 */
function body(incoming: IncomingMessage, maxBodyBytes: number) {
  let size = 0;
  let discarded = false;
  const discard = () => {
    if (discarded || incoming.complete || incoming.destroyed) return;
    discarded = true;
    incoming.resume();
  };
  const stream = new ReadableStream<Uint8Array>({
    start(controller) {
      incoming.on("data", (chunk: Buffer) => {
        size += chunk.length;
        if (size > maxBodyBytes) {
          if (!discarded) controller.error(new Error("The request is too large."));
          incoming.destroy();
        } else if (!discarded) {
          controller.enqueue(new Uint8Array(chunk));
          if ((controller.desiredSize ?? 0) <= 0) incoming.pause();
        }
      });
      incoming.on("end", () => {
        if (!discarded && size <= maxBodyBytes) controller.close();
      });
      incoming.on("error", (error) => {
        if (!discarded) controller.error(error);
      });
    },
    pull() {
      incoming.resume();
    },
    cancel: discard,
  }, new ByteLengthQueuingStrategy({ highWaterMark: bodyReadAheadBytes }));
  return { stream, discard };
}

import { request as httpRequest } from "node:http";
import type { AddressInfo } from "node:net";
import { afterEach, expect, test } from "vitest";
import { maxBodyBytes, uploadPath } from "../src/host/gate";
import { serve } from "../src/host/node";

// Node's HTTP server in front of the gate: what a request and a reply look like on a real socket.

let close: (() => void) | undefined;
afterEach(() => close?.());

async function listen(respond: (request: Request) => Promise<Response>) {
  const server = serve(respond);
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  close = () => {
    server.closeAllConnections();
    server.close();
  };
  return `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
}

test("hands the gate the request and writes back its reply, cookies apart", async () => {
  const base = await listen(async (request) => {
    const headers = new Headers({ "content-type": "application/json" });
    headers.append("set-cookie", "a=1; Path=/");
    headers.append("set-cookie", "b=2; Path=/");
    return new Response(JSON.stringify({ method: request.method, path: new URL(request.url).pathname,
      login: request.headers.get("tailscale-user-login"), body: await request.text() }), { status: 201, headers });
  });
  const response = await fetch(`${base}/t/1?x=2`, { method: "POST", headers: { "tailscale-user-login": "me@example.com" }, body: "hello" });
  expect(response.status).toBe(201);
  expect(response.headers.getSetCookie()).toEqual(["a=1; Path=/", "b=2; Path=/"]);
  expect(await response.json()).toEqual({ method: "POST", path: "/t/1", login: "me@example.com", body: "hello" });
});

test("streams a reply as it is written and ends it when the page leaves", async () => {
  let cancelled = false;
  const base = await listen(async () => new Response(new ReadableStream<Uint8Array>({
    start(controller) {
      controller.enqueue(new TextEncoder().encode("event: ping\ndata: {}\n\n"));
    },
    cancel() {
      cancelled = true;
    },
  }), { headers: { "content-type": "text/event-stream" } }));
  const abort = new AbortController();
  const response = await fetch(`${base}/api/events`, { signal: abort.signal });
  const reader = response.body?.getReader();
  expect(new TextDecoder().decode((await reader?.read())?.value)).toBe("event: ping\ndata: {}\n\n");
  abort.abort();
  await expect.poll(() => cancelled).toBe(true);
});

test("cuts off a body longer than a message can be", async () => {
  let failed = false;
  const base = await listen(async (request) => {
    try {
      await request.text();
    } catch {
      failed = true;
    }
    return new Response("done");
  });
  await fetch(`${base}/`, { method: "POST", body: "x".repeat(maxBodyBytes + 1) }).catch(() => {});
  await expect.poll(() => failed).toBe(true);
});

test("takes a longer body where a file is sent", async () => {
  let read = 0;
  const base = await listen(async (request) => {
    read = (await request.arrayBuffer()).byteLength;
    return new Response("done");
  });
  await fetch(`${base}${uploadPath}?x=1`, { method: "POST", body: "x".repeat(maxBodyBytes + 1) });
  expect(read).toBe(maxBodyBytes + 1);
});

test("answers a file it turns away without taking the file in", async () => {
  let asked: Request | undefined;
  const base = await listen(async (request) => {
    asked = request;
    return new Response('{"error":"unpaired"}', { status: 401 });
  });
  // Longer than is read ahead: the rest is let go by, and the answer still arrives.
  const response = await fetch(`${base}${uploadPath}`, { method: "POST", body: new Uint8Array(8 * 1024 * 1024) });
  expect(response.status).toBe(401);
  expect(await response.json()).toEqual({ error: "unpaired" });
  expect(asked?.bodyUsed).toBe(false);
});

test("reads a file no faster than it is taken", async () => {
  const total = 40 * 1024 * 1024;
  let take = () => {};
  const slowDisk = new Promise<void>((resolve) => {
    take = resolve;
  });
  const base = await listen(async (request) => {
    const reader = request.body!.getReader();
    let read = 0;
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      // The first of it is written, and the disk takes its time over that.
      if (read === 0) await slowDisk;
      read += value.length;
    }
    return new Response(String(read));
  });
  const url = new URL(`${base}${uploadPath}`);
  let handedOver = false;
  const sending = httpRequest({ host: url.hostname, port: url.port, path: url.pathname, method: "POST", headers: { "content-length": total } });
  const answer = new Promise<string>((resolve, reject) => {
    sending.on("error", reject);
    sending.on("response", (response) => {
      let text = "";
      response.on("data", (chunk: Buffer) => (text += chunk.toString()));
      response.on("end", () => resolve(text));
    });
  });
  sending.end(Buffer.alloc(total), () => {
    handedOver = true;
  });
  await new Promise((resolve) => setTimeout(resolve, 300));
  // The connection holds what its buffers take and no more: the rest waits with the sender, not in the server's memory.
  expect(handedOver).toBe(false);
  take();
  expect(await answer).toBe(String(total));
  expect(handedOver).toBe(true);
});

test("answers 500 when the gate throws", async () => {
  const base = await listen(async () => {
    throw new Error("boom");
  });
  const response = await fetch(`${base}/`);
  expect(response.status).toBe(500);
  expect(await response.json()).toEqual({ error: "server" });
});

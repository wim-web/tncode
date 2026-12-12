import assert from "node:assert/strict";
import { chmodSync, existsSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, test } from "vitest";
import { maxBodyBytes } from "../src/host/gate";
import { patientRequestFactor } from "../src/host/hub";
import { createUploads } from "../src/host/uploads";
import { maxFilesPerMessage, maxUploadBytes, type AccountLimits, type Device, type ModelPicker, type Outcome, type PermissionPicker,
  type ThreadUpdate, type WorkspacePicker } from "../src/shared/protocol";
import { Browser, host, origin, pair, startHost, threadID } from "./harness";

describe("the gate", () => {
  test("turns away what did not come through its address or Tailscale", async () => {
    const server = await startHost();
    const wrongHost = await server.respond(new Request("http://evil.example/", { headers: { host: "evil.example", "tailscale-user-login": "me@example.com" } }));
    expect(wrongHost.status).toBe(421);

    const browser = server.browser();
    expect((await browser.request("/", { headers: { origin: "https://other.example" } })).status).toBe(403);
    // Another page of the same tailnet, or another port of the Mac, is the same site to the cookie but not the same origin.
    expect((await browser.request("/api/events", { headers: { "sec-fetch-site": "same-site" } })).status).toBe(403);
    expect((await browser.request("/_serverFn/anything", { method: "POST", body: "{}" })).status).toBe(403);

    const direct = server.browser(null);
    const page = await direct.request("/");
    expect(page.status).toBe(403);
    expect(await page.text()).toContain("Open this page through Tailscale.");
    expect((await direct.request("/api/events")).status).toBe(403);
  });

  test("answers every request with the page's security policy", async () => {
    const server = await startHost();
    const response = await server.browser().request("/");
    const policy = response.headers.get("content-security-policy") ?? "";
    const nonce = /'nonce-([^']+)'/.exec(policy)?.[1];
    expect(nonce).toBeTruthy();
    expect(policy).toContain("default-src 'none'");
    expect(policy).toContain("frame-ancestors 'none'");
    expect(policy).toContain("frame-src 'self'");
    expect(policy).toContain("img-src 'self' data: blob: https:");
    expect(response.headers.get("x-content-type-options")).toBe("nosniff");
    // Every inline script the server wrote carries the response's nonce; nothing else may run.
    const html = await response.text();
    const scripts = html.match(/<script\b[^>]*>/g) ?? [];
    expect(scripts.length).toBeGreaterThan(0);
    for (const script of scripts) expect(script).toContain(`nonce="${nonce}"`);
    expect(html).not.toMatch(/\sstyle="/);
  });

  test("serves the page's files and the Home Screen's, and nothing beside them", async () => {
    const server = await startHost();
    const browser = server.browser(null);
    const manifest = await browser.request("/manifest.webmanifest");
    expect(manifest.headers.get("content-type")).toBe("application/manifest+json");
    expect((await manifest.json()).name).toBe("tncode");
    const icon = new Uint8Array(await (await browser.request("/icon-180.png")).arrayBuffer());
    expect([...icon.slice(0, 4)]).toEqual([137, 80, 78, 71]);

    const html = await (await server.browser().request("/")).text();
    const style = /href="(\/assets\/[^"]+\.css)"/.exec(html)?.[1];
    expect(style).toBeTruthy();
    const sheet = await browser.request(style ?? "");
    expect(sheet.status).toBe(200);
    expect(sheet.headers.get("content-type")).toBe("text/css; charset=utf-8");
    expect(sheet.headers.get("cache-control")).toContain("immutable");

    const outside = await server.browser().request("/assets/..%2f..%2fpackage.json");
    expect(await outside.text()).not.toContain("tncode-remote");
  });
});

describe("HTML previews", () => {
  const widget = `/api/preview?threadID=${threadID.toLowerCase()}&messageID=widget+%231&kind=widget`;
  const visualization = `/api/preview?threadID=${threadID}&messageID=answer&kind=visualization&line=2`;
  const frame = { headers: { "sec-fetch-site": "same-origin", "sec-fetch-dest": "iframe" } };

  test("serves HTML to a paired device framing a preview from a message it watches", async () => {
    const server = await startHost();
    const browser = server.browser();
    try {
      expect((await browser.request(widget, frame)).status).toBe(401);
      await pair(server, browser);
      const stream = await browser.events(threadID);
      server.hub.handle({ type: "thread", threadID, messages: [
        { id: "widget #1", role: "assistant", text: "Plot", widget: true },
        { id: "answer", role: "assistant", text: "A diagram", visualizations: [{ line: 2, title: "Diagram" }] },
        { id: "user", role: "user", text: "A prompt", widget: true },
      ] });

      const outsider = server.browser();
      await pair(server, outsider);
      expect((await outsider.request(widget, frame)).status).toBe(404);
      expect((await browser.request(widget, { headers: { "sec-fetch-site": "same-origin", "sec-fetch-dest": "document" } })).status).toBe(403);
      expect((await browser.request(widget, { headers: { "sec-fetch-site": "same-site", "sec-fetch-dest": "iframe" } })).status).toBe(403);
      expect((await browser.request(widget, { headers: { "sec-fetch-dest": "iframe" } })).status).toBe(403);
      expect((await browser.request(widget, { ...frame, method: "HEAD" })).status).toBe(405);
      for (const bad of [`${widget}&path=local.html`, `${widget}&line=1`, visualization.replace("line=2", "line=2.5")]) {
        expect((await browser.request(bad, frame)).status).toBe(400);
      }
      for (const absent of [widget.replace("widget+%231", "user"), widget.replace("widget+%231", "answer"),
        visualization.replace("line=2", "line=1")]) {
        expect((await browser.request(absent, frame)).status).toBe(404);
      }
      expect(server.heard("preview")).toHaveLength(0);

      for (const [path, wanted] of [
        [widget, { messageID: "widget #1", kind: "widget" }],
        [visualization, { messageID: "answer", kind: "visualization", line: 2 }],
      ] as const) {
        const fetching = browser.request(path, frame);
        const request = server.heard("preview").at(-1);
        assert(request);
        expect(request).toMatchObject({ threadID, ...wanted });
        const staged = join(server.uploads, `preview-${request.id}.html`);
        expect(existsSync(staged)).toBe(true);
        const content = '<button onclick="this.textContent = \'Done\'">Plot</button>';
        writeFileSync(staged, content);
        server.hub.handle({ type: "result", id: request.id });
        const response = await fetching;
        expect(response.status).toBe(200);
        expect(response.headers.get("content-type")).toBe("text/html; charset=utf-8");
        expect(response.headers.get("cache-control")).toBe("no-store");
        expect(response.headers.get("x-frame-options")).toBe("SAMEORIGIN");
        expect(response.headers.get("referrer-policy")).toBe("no-referrer");
        expect(response.headers.get("x-content-type-options")).toBe("nosniff");
        const directives = response.headers.get("content-security-policy")?.split("; ");
        for (const directive of ["sandbox allow-scripts", "default-src 'none'", "script-src 'unsafe-inline'", "connect-src 'none'",
          "form-action 'none'", "base-uri 'none'", "frame-src 'none'", "frame-ancestors 'self'"]) {
          expect(directives).toContain(directive);
        }
        const html = await response.text();
        expect(html).toContain(content);
        expect(html).toContain('name="viewport"');
        expect(html).toContain("--color-accent:");
        expect(existsSync(staged)).toBe(false);
      }

      await stream.close();
      expect((await browser.request(widget, frame)).status).toBe(404);
    } finally {
      server.hub.close();
      rmSync(server.uploads, { recursive: true, force: true });
    }
  });

  test("discards a preview if its device is revoked during loading", async () => {
    const server = await startHost();
    const browser = server.browser();
    try {
      const device = await pair(server, browser);
      const stream = await browser.events(threadID);
      server.hub.handle({ type: "thread", threadID, messages: [
        { id: "widget #1", role: "assistant", text: "Plot", widget: true },
      ] });
      const fetching = browser.request(widget, frame);
      const [request] = server.heard("preview");
      assert(request);
      const staged = join(server.uploads, `preview-${request.id}.html`);
      writeFileSync(staged, "<p>Private plot</p>");
      server.hub.handle({ type: "revoke", id: device.id });
      server.hub.handle({ type: "result", id: request.id });
      const response = await fetching;
      expect(response.status).toBe(401);
      expect(await response.text()).not.toContain("Private plot");
      expect(existsSync(staged)).toBe(false);
      await stream.close();
    } finally {
      server.hub.close();
      rmSync(server.uploads, { recursive: true, force: true });
    }
  });
});

describe("thread images", () => {
  const messageID = "answer #1";
  const attachmentID = "8f03ebd0-4f7a-4d00-b996-084570934c3f";
  const imagePath = "/workspace/with space/cat+dog.png";
  const pathImage = `/api/image?${new URLSearchParams({ threadID: threadID.toLowerCase(), messageID,
    size: "thumb", path: imagePath })}`;
  const attachmentImage = `/api/image?${new URLSearchParams({ threadID, messageID, size: "full", attachmentID })}`;
  const png = Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP1sAAAAASUVORK5CYII=", "base64");

  test("serves a PNG only to the paired device watching its message", async () => {
    const server = await startHost();
    const browser = server.browser();
    expect((await browser.request(pathImage)).status).toBe(401);

    try {
      await pair(server, browser);
      const stream = await browser.events(threadID);
      server.hub.handle({ type: "thread", threadID, messages: [
        { id: messageID, role: "assistant", text: "A photo" },
      ] });

      const outsider = server.browser();
      await pair(server, outsider);
      expect((await outsider.request(pathImage)).status).toBe(404);
      expect((await browser.request(pathImage, { headers: { "sec-fetch-site": "cross-site" } })).status).toBe(403);
      expect((await browser.request(pathImage, { method: "HEAD" })).status).toBe(405);
      for (const bad of [
        `${pathImage}&attachmentID=${attachmentID}`,
        `${pathImage}&path=duplicate`,
        pathImage.replace("thumb", "other"),
        pathImage.replace("path=", "unknown="),
        pathImage.replace(/path=.*/, "path=%FF"),
        pathImage.replace(/path=.*/, "path=%00"),
        attachmentImage.replace(attachmentID, "../image.png"),
      ]) {
        expect((await browser.request(bad)).status).toBe(400);
      }
      expect(server.heard("image")).toHaveLength(0);

      const fetching = browser.request(pathImage);
      const [request] = server.heard("image");
      assert(request);
      expect(request).toMatchObject({ threadID, messageID, size: "thumb", path: imagePath });
      const staged = join(server.uploads, `image-${request.id}.png`);
      writeFileSync(staged, png);
      server.hub.handle({ type: "result", id: request.id });
      const response = await fetching;
      expect(response.status).toBe(200);
      expect(response.headers.get("content-type")).toBe("image/png");
      expect(response.headers.get("cache-control")).toBe("no-store");
      expect(Buffer.from(await response.arrayBuffer())).toEqual(png);
      expect(existsSync(staged)).toBe(false);

      await stream.close();
      expect((await browser.request(pathImage)).status).toBe(404);
    } finally {
      server.hub.close();
      rmSync(server.uploads, { recursive: true, force: true });
    }
  });

  test("cleans up a timed-out image and a completed image for a revoked device", async () => {
    const server = await startHost({ requestTimeoutMs: 60 });
    const browser = server.browser();
    try {
      const device = await pair(server, browser);
      await browser.events(threadID);
      server.hub.handle({ type: "thread", threadID, messages: [
        { id: messageID, role: "user", text: "", attachments: ["photo.png"], imageAttachments: [{ index: 0, id: attachmentID }] },
      ] });

      const waiting = browser.request(attachmentImage);
      const [timedOut] = server.heard("image");
      assert(timedOut);
      expect(timedOut).toMatchObject({ threadID, messageID, size: "full", attachmentID });
      const late = join(server.uploads, `image-${timedOut.id}.png`);
      expect(existsSync(late)).toBe(true);
      expect((await waiting).status).toBe(504);
      expect(existsSync(late)).toBe(false);
      server.hub.handle({ type: "result", id: timedOut.id });

      const fetching = browser.request(attachmentImage);
      const [, revoked] = server.heard("image");
      assert(revoked);
      const staged = join(server.uploads, `image-${revoked.id}.png`);
      writeFileSync(staged, png);
      server.hub.handle({ type: "revoke", id: device.id });
      server.hub.handle({ type: "result", id: revoked.id });
      expect((await fetching).status).toBe(401);
      expect(readdirSync(server.uploads)).toEqual([]);
    } finally {
      server.hub.close();
      rmSync(server.uploads, { recursive: true, force: true });
    }
  });
});

describe("pairing", () => {
  test("shows where to find the code, in the device's language", async () => {
    const server = await startHost();
    const browser = server.browser();
    expect(await (await browser.request("/")).text()).toContain("Pair with tncode");
    browser.language = "ja-JP";
    const html = await (await browser.request("/")).text();
    expect(html).toContain("tncode とペアリング");
    expect(html).toContain('<html lang="ja">');
  });

  test("pairs with the code the app opened, once", async () => {
    const server = await startHost();
    const browser = server.browser();
    server.hub.handle({ type: "pairing", code: "12345678", expiresAt: 1_700_000_300_000 });

    expect(await browser.call("pairDevice", "POST", { code: "0000 0000" })).toEqual({ ok: false, error: "code", remaining: 4 });
    expect(browser.cookie).toBeUndefined();

    expect(await browser.call("pairDevice", "POST", { code: "1234 5678" })).toEqual({ ok: true });
    expect(browser.cookie).toBeTruthy();
    const [paired] = server.heard("paired");
    expect(paired?.device).toMatchObject({ login: "me@example.com", name: "iPhone" });
    // The app saves a hash; the token itself stays in the device's cookie.
    expect(paired?.device.tokenHash).not.toContain(browser.cookie);
    expect(server.heard("pairingEnded")).toEqual([{ type: "pairingEnded", reason: "used" }]);

    expect(await server.browser().call("pairDevice", "POST", { code: "1234 5678" })).toEqual({ ok: false, error: "closed" });
    expect(await browser.call("getSession", "GET")).toMatchObject({ paired: true, device: "iPhone", appName: "tncode" });
  });

  test("sets a cookie the page's scripts and other sites cannot use", async () => {
    const server = await startHost();
    server.hub.handle({ type: "pairing", code: "12345678", expiresAt: 1_700_000_300_000 });
    const seen: string[] = [];
    const watched = new Browser(async (request) => {
      const response = await server.respond(request);
      seen.push(...response.headers.getSetCookie());
      return response;
    }, "me@example.com");
    await watched.call("pairDevice", "POST", { code: "12345678" });
    expect(seen).toHaveLength(1);
    expect(seen[0]).toMatch(/^__Host-tncode-remote=[\w-]+; Path=\/; Max-Age=\d+; Secure; HttpOnly; SameSite=Strict$/);
  });

  test("closes after five wrong codes", async () => {
    const server = await startHost();
    const browser = server.browser();
    server.hub.handle({ type: "pairing", code: "12345678", expiresAt: 1_700_000_300_000 });
    for (let attempt = 0; attempt < 5; attempt += 1) await browser.call("pairDevice", "POST", { code: "11111111" });
    expect(server.heard("pairingEnded")).toEqual([{ type: "pairingEnded", reason: "attempts" }]);
    expect(await browser.call("pairDevice", "POST", { code: "12345678" })).toEqual({ ok: false, error: "closed" });
  });

  test("closes when its time runs out", async () => {
    const server = await startHost();
    server.hub.handle({ type: "pairing", code: "12345678", expiresAt: 1_700_000_300_000 });
    server.advance(300_001);
    expect(await server.browser().call("pairDevice", "POST", { code: "12345678" })).toEqual({ ok: false, error: "closed" });
  });
});

describe("a paired device", () => {
  test("counts only from the Tailscale account it paired from", async () => {
    const server = await startHost();
    const browser = server.browser();
    await pair(server, browser);
    const other = server.browser("someone@example.com");
    other.cookie = browser.cookie;
    expect(await other.call("getSession", "GET")).toMatchObject({ paired: false });
    expect((await other.events()).response.status).toBe(401);
    expect(await other.call<Outcome>("sendMessage", "POST", { threadID, text: "hi" })).toEqual({ ok: false, error: "unpaired" });
    expect(server.heard("send")).toEqual([]);
  });

  test("sees the page instead of the pairing screen", async () => {
    const server = await startHost();
    const browser = server.browser();
    expect(await (await browser.request("/")).text()).toContain("Pair with tncode");
    await pair(server, browser);
    const html = await (await browser.request("/")).text();
    expect(html).not.toContain("Pair with tncode");
    expect(html).toContain('class="wordmark"');
    expect(await (await browser.request(`/t/${threadID}`)).text()).toContain('class="bar thread-bar"');
  });

  test("hears the thread list and the thread it shows, a change at a time", async () => {
    const server = await startHost();
    const browser = server.browser();
    await pair(server, browser);
    const list = { projects: [{ id: "p1", title: "tncode", monogram: "TN", threads: [{ id: threadID, title: "Stage 2", status: "working" as const }] }], snoozed: [], settled: [] };
    server.hub.handle({ type: "threads", ...list });

    const stream = await browser.events(threadID.toLowerCase());
    expect(stream.response.headers.get("content-type")).toBe("text/event-stream; charset=utf-8");
    expect(await stream.next()).toEqual({ event: "threads", data: list });
    expect(server.heard("watch")).toEqual([{ type: "watch", threadID }]);
    expect(server.heard("clients").at(-1)).toEqual({ type: "clients", count: 1 });

    server.hub.handle({ type: "thread", threadID, phase: "running", title: "Stage 2",
      messages: [{ id: "m1", role: "user", text: "Go" }], partial: "Work" });
    server.hub.handle({ type: "thread", threadID, phase: "running", title: "Stage 2", from: 1, partialFrom: 4, partial: "ing" });
    const first = (await stream.next())?.data as ThreadUpdate;
    expect(first).toMatchObject({ from: 0, messages: [{ id: "m1" }], partial: "Work", phase: "running" });
    expect((await stream.next())?.data).toMatchObject({ from: 1, messages: [], partialFrom: 4, partial: "ing" });

    // A second page of the same thread starts from everything so far.
    const second = await browser.events(threadID);
    await second.next();
    expect((await second.next())?.data).toMatchObject({ from: 0, messages: [{ id: "m1" }], partialFrom: 0, partial: "Working" });

    // An update that does not continue what the server holds asks the app for the thread again.
    server.hub.handle({ type: "thread", threadID, phase: "ready", from: 5 });
    expect(server.heard("watch")).toHaveLength(2);

    await stream.close();
    await second.close();
    await new Promise((resolve) => setTimeout(resolve, 40));
    expect(server.heard("unwatch")).toEqual([{ type: "unwatch", threadID }]);
    expect(server.heard("clients").at(-1)).toEqual({ type: "clients", count: 0 });
  });

  test("sends, stops and answers through the app, and hears how it went", async () => {
    const server = await startHost();
    const browser = server.browser();
    const device = await pair(server, browser);

    const sending = browser.call<Outcome>("sendMessage", "POST", { threadID: threadID.toLowerCase(), text: "Add tests" });
    await expect.poll(() => server.heard("send").length).toBe(1);
    const [send] = server.heard("send");
    expect(send).toMatchObject({ threadID, text: "Add tests", device: device.id });
    server.hub.handle({ type: "result", id: send?.id ?? "" });
    expect(await sending).toEqual({ ok: true });

    const stopping = browser.call<Outcome>("stopTurn", "POST", { threadID });
    await expect.poll(() => server.heard("stop").length).toBe(1);
    server.hub.handle({ type: "result", id: server.heard("stop")[0]?.id ?? "", error: "Nothing is running." });
    expect(await stopping).toEqual({ ok: false, error: "Nothing is running." });

    const approving = browser.call<Outcome>("answerApproval", "POST", { threadID, approvalID: "req-1", approve: true });
    await expect.poll(() => server.heard("approval").length).toBe(1);
    expect(server.heard("approval")[0]).toMatchObject({ threadID, approvalID: "req-1", approve: true });
    // An app that does not answer is not waited for forever.
    expect(await approving).toEqual({ ok: false, error: "timeout" });

    expect(await browser.call<Outcome>("sendMessage", "POST", { threadID, text: "  " })).toEqual({ ok: false, error: "empty" });
    await expect(browser.call("sendMessage", "POST", { threadID: "not-a-thread", text: "x" })).rejects.toBeTruthy();
    expect(server.heard("send")).toHaveLength(1);
  });

  test("sends a message's files ahead and names them in the message", async () => {
    const server = await startHost();
    const browser = server.browser();
    const device = await pair(server, browser);
    // Only a paired device's own page leaves a file, and none larger than the Mac composer reads.
    expect((await server.browser().upload("notes")).status).toBe(401);
    expect((await browser.upload("notes", { "sec-fetch-site": "cross-site" })).status).toBe(403);
    expect((await browser.upload("notes", { "content-length": String(maxUploadBytes + 1) })).status).toBe(413);
    expect((await browser.upload("")).status).toBe(400);
    expect(readdirSync(server.uploads)).toEqual([]);

    // A file is longer than a message may be, and is kept under a name the server made up.
    const notes = "n".repeat(maxBodyBytes + 1);
    const sent = await browser.upload(notes);
    expect(sent.status).toBe(200);
    const { id } = (await sent.json()) as { id: string };
    expect(id).toMatch(/^[0-9a-f-]{36}$/);
    expect(readFileSync(join(server.uploads, id), "utf8")).toBe(notes);

    // Another device cannot send it, and a made-up name is not looked for.
    const other = server.browser();
    await pair(server, other);
    expect(await other.call<Outcome>("sendMessage", "POST", { threadID, text: "Mine", attachments: [{ id, name: "notes.txt" }] }))
      .toEqual({ ok: false, error: "attachment" });
    expect(await browser.call<Outcome>("sendMessage", "POST", { threadID, text: "", attachments: [{ id: "../../etc/passwd", name: "x" }] }))
      .toEqual({ ok: false, error: "attachment" });
    expect(server.heard("send")).toHaveLength(0);

    // The files alone make a message. One the app refuses keeps them for another try.
    const refused = browser.call<Outcome>("sendMessage", "POST", { threadID, text: "", attachments: [{ id, name: "notes.txt" }] });
    await expect.poll(() => server.heard("send").length).toBe(1);
    expect(server.heard("send")[0]).toMatchObject({ threadID, text: "", attachments: [{ id, name: "notes.txt" }], device: device.id });
    server.hub.handle({ type: "result", id: server.heard("send")[0]?.id ?? "", error: "notes.txt: The file is empty." });
    expect(await refused).toEqual({ ok: false, error: "notes.txt: The file is empty." });
    expect(existsSync(join(server.uploads, id))).toBe(true);

    // Once the app took the message, the server keeps the file no longer.
    const sending = browser.call<Outcome>("sendMessage", "POST", { threadID, text: "See these", attachments: [{ id, name: "notes.txt" }] });
    await expect.poll(() => server.heard("send").length).toBe(2);
    server.hub.handle({ type: "result", id: server.heard("send")[1]?.id ?? "" });
    expect(await sending).toEqual({ ok: true });
    expect(existsSync(join(server.uploads, id))).toBe(false);
    expect(await browser.call<Outcome>("sendMessage", "POST", { threadID, text: "Again", attachments: [{ id, name: "notes.txt" }] }))
      .toEqual({ ok: false, error: "attachment" });

    await expect(browser.call("sendMessage", "POST", { threadID, text: "x",
      attachments: Array.from({ length: maxFilesPerMessage + 1 }, () => ({ id, name: "n" })) })).rejects.toBeTruthy();
  });

  test("takes a file back, and drops what a removed device left", async () => {
    const server = await startHost();
    const browser = server.browser();
    const device = await pair(server, browser);
    const first = ((await (await browser.upload("one")).json()) as { id: string }).id;
    const second = ((await (await browser.upload("two")).json()) as { id: string }).id;
    await browser.call("discardUpload", "POST", { id: first });
    expect(readdirSync(server.uploads)).toEqual([second]);

    // A file left waiting half an hour is not kept.
    server.advance(31 * 60_000);
    const third = ((await (await browser.upload("three")).json()) as { id: string }).id;
    expect(readdirSync(server.uploads)).toEqual([third]);

    server.hub.handle({ type: "revoke", id: device.id });
    expect(readdirSync(server.uploads)).toEqual([]);
  });

  test("keeps a message on its way after its page stopped waiting, and does not send it twice", async () => {
    const server = await startHost({ requestTimeoutMs: 20 });
    const browser = server.browser();
    await pair(server, browser);
    const id = ((await (await browser.upload("notes")).json()) as { id: string }).id;
    const key = "0a1b2c3d-0000-4000-8000-000000000001";
    const message = { threadID, text: "See this", attachments: [{ id, name: "notes.txt" }], key };

    // The Mac is still reading the file when the page stops waiting: the message stays on its way.
    expect(await browser.call<Outcome>("sendMessage", "POST", message)).toEqual({ ok: false, error: "pending" });
    expect(server.heard("send")).toHaveLength(1);
    expect(existsSync(join(server.uploads, id))).toBe(true);
    // Asked again, it is the same message: the Mac is not asked twice, and its answer reaches whoever waits.
    const again = browser.call<Outcome>("sendMessage", "POST", message);
    const third = browser.call<Outcome>("sendMessage", "POST", { ...message, key: key.toUpperCase() });
    await new Promise((resolve) => setTimeout(resolve, 20));
    server.hub.handle({ type: "result", id: server.heard("send")[0]?.id ?? "" });
    expect(await again).toEqual({ ok: true });
    expect(await third).toEqual({ ok: true });
    expect(server.heard("send")).toHaveLength(1);
    // The file left with the message, though the page that sent it had stopped waiting.
    expect(existsSync(join(server.uploads, id))).toBe(false);
    // A page that never heard the answer asks once more, and hears it.
    expect(await browser.call<Outcome>("sendMessage", "POST", message)).toEqual({ ok: true });
    expect(server.heard("send")).toHaveLength(1);

    // The Mac never says how another one went: it is given up, and the next ask reaches the Mac again.
    const lost = { threadID, text: "Anyone?", key: "0a1b2c3d-0000-4000-8000-000000000004" };
    expect(await browser.call<Outcome>("sendMessage", "POST", lost)).toEqual({ ok: false, error: "pending" });
    expect(await browser.call<Outcome>("sendMessage", "POST", lost)).toEqual({ ok: false, error: "pending" });
    expect(server.heard("send")).toHaveLength(2);
    await new Promise((resolve) => setTimeout(resolve, 20 * patientRequestFactor + 100));
    void browser.call<Outcome>("sendMessage", "POST", lost).catch(() => {});
    await expect.poll(() => server.heard("send").length).toBe(3);
  });

  test("delivers a message once for its key, and tries again only what the Mac refused", async () => {
    const server = await startHost();
    const browser = server.browser();
    await pair(server, browser);
    const key = "0a1b2c3d-0000-4000-8000-000000000002";

    const first = browser.call<Outcome>("sendMessage", "POST", { threadID, text: "See this", key });
    await expect.poll(() => server.heard("send").length).toBe(1);
    server.hub.handle({ type: "result", id: server.heard("send")[0]?.id ?? "", error: "Open this thread on your Mac to send it a message." });
    expect(await first).toEqual({ ok: false, error: "Open this thread on your Mac to send it a message." });
    // What the Mac refused is not remembered: asking again tries again.
    const retried = browser.call<Outcome>("sendMessage", "POST", { threadID, text: "See this", key });
    await expect.poll(() => server.heard("send").length).toBe(2);
    server.hub.handle({ type: "result", id: server.heard("send")[1]?.id ?? "" });
    expect(await retried).toEqual({ ok: true });
    expect(await browser.call<Outcome>("sendMessage", "POST", { threadID, text: "See this", key })).toEqual({ ok: true });
    expect(server.heard("send")).toHaveLength(2);
    // Another device's message is its own, whatever key it has.
    const other = server.browser();
    await pair(server, other);
    const theirs = other.call<Outcome>("sendMessage", "POST", { threadID, text: "Mine", key });
    await expect.poll(() => server.heard("send").length).toBe(3);
    server.hub.handle({ type: "result", id: server.heard("send")[2]?.id ?? "" });
    expect(await theirs).toEqual({ ok: true });

    // A thread is made once too, and the page that asks again is told which thread it became.
    const thread = { projectID: null, text: "Slow start", key: "0a1b2c3d-0000-4000-8000-000000000003" };
    const starting = browser.call<Outcome>("createThread", "POST", thread);
    const restarting = browser.call<Outcome>("createThread", "POST", thread);
    await expect.poll(() => server.heard("create").length).toBe(1);
    server.hub.handle({ type: "result", id: server.heard("create")[0]?.id ?? "", threadID });
    expect(await starting).toEqual({ ok: true, threadID });
    expect(await restarting).toEqual({ ok: true, threadID });
    expect(await browser.call<Outcome>("createThread", "POST", thread)).toEqual({ ok: true, threadID });
    expect(server.heard("create")).toHaveLength(1);
    // A key that is not one is no key: each ask stands alone.
    const loose = browser.call<Outcome>("createThread", "POST", { projectID: null, text: "Slow start", key: "again" });
    await expect.poll(() => server.heard("create").length).toBe(2);
    server.hub.handle({ type: "result", id: server.heard("create")[1]?.id ?? "", threadID });
    expect(await loose).toEqual({ ok: true, threadID });
  });

  test("holds a device to what it may keep waiting, however its files arrive", async () => {
    const folder = mkdtempSync(join(tmpdir(), "tncode-remote-uploads-"));
    let time = 0;
    const uploads = createUploads({ directory: () => folder, now: () => time, maxFiles: 3, maxBytes: 1000 });
    const device = { id: "d1" } as Device;
    const body = (bytes: number, chunk = 100) => new ReadableStream<Uint8Array>({
      start(controller) {
        for (let sent = 0; sent < bytes; sent += chunk) controller.enqueue(new Uint8Array(Math.min(chunk, bytes - sent)));
        controller.close();
      },
    });
    try {
      // Side by side, no one of three files is too large, and together they are: the bytes count as they arrive.
      const together = await Promise.all([uploads.save(device, body(400)), uploads.save(device, body(400)), uploads.save(device, body(400))]);
      expect(together.filter((outcome) => outcome.ok)).toHaveLength(2);
      expect(together.find((outcome) => !outcome.ok)).toEqual({ ok: false, error: "busy" });
      expect(readdirSync(folder)).toHaveLength(2);
      // The one that was refused left nothing behind, on disk or in the count.
      expect(await uploads.save(device, body(200))).toMatchObject({ ok: true });
      expect(await uploads.save(device, body(1))).toEqual({ ok: false, error: "busy" });
      expect(await uploads.save({ id: "d2" } as Device, body(1000))).toMatchObject({ ok: true });

      // What waited too long goes when its time is up, without anyone asking for anything.
      time = 31 * 60_000;
      uploads.sweep();
      expect(readdirSync(folder)).toEqual([]);
      expect(await uploads.save(device, body(500))).toMatchObject({ ok: true });

      // A device removed while its file arrives does not leave the file behind.
      let finish = () => {};
      const slow = uploads.save(device, new ReadableStream<Uint8Array>({
        start(controller) {
          controller.enqueue(new Uint8Array(10));
          finish = () => controller.close();
        },
      }));
      await new Promise((resolve) => setTimeout(resolve, 10));
      uploads.forget(device.id);
      finish();
      expect(await slow).toEqual({ ok: false, error: "failed" });
      expect(readdirSync(folder)).toEqual([]);
      expect(uploads.count).toBe(0);

      // A folder that cannot be written to refuses the file, and the server goes on.
      chmodSync(folder, 0o500);
      expect(await uploads.save(device, body(300))).toEqual({ ok: false, error: "failed" });
      chmodSync(folder, 0o700);
      expect(readdirSync(folder)).toEqual([]);
      expect(await uploads.save(device, body(300))).toMatchObject({ ok: true });
    } finally {
      uploads.close();
      chmodSync(folder, 0o700);
      rmSync(folder, { recursive: true, force: true });
    }
  });

  test("starts a thread in a project or without one, and hears which thread it became", async () => {
    const server = await startHost();
    const browser = server.browser();
    const device = await pair(server, browser);
    const projectID = "9B2C3D4E-0000-4000-8000-00000000ABCD";

    const starting = browser.call<Outcome>("createThread", "POST", { projectID: projectID.toLowerCase(), text: "Fix the build" });
    await expect.poll(() => server.heard("create").length).toBe(1);
    const [create] = server.heard("create");
    expect(create).toMatchObject({ projectID, text: "Fix the build", device: device.id });
    expect(create?.attachments).toBeUndefined();
    server.hub.handle({ type: "result", id: create?.id ?? "", threadID });
    expect(await starting).toEqual({ ok: true, threadID });

    const scratch = browser.call<Outcome>("createThread", "POST", { projectID: null, text: "A quick question" });
    await expect.poll(() => server.heard("create").length).toBe(2);
    expect(server.heard("create")[1]).toMatchObject({ projectID: null, text: "A quick question" });
    server.hub.handle({ type: "result", id: server.heard("create")[1]?.id ?? "", error: "Sign in to Claude first." });
    expect(await scratch).toEqual({ ok: false, error: "Sign in to Claude first." });

    expect(await browser.call<Outcome>("createThread", "POST", { projectID, text: " " })).toEqual({ ok: false, error: "empty" });
    await expect(browser.call("createThread", "POST", { projectID: "not-a-project", text: "x" })).rejects.toBeTruthy();
    expect(await server.browser().call<Outcome>("createThread", "POST", { projectID, text: "x" })).toEqual({ ok: false, error: "unpaired" });
    expect(server.heard("create")).toHaveLength(2);
  });

  test("waits longer for the app where it has a worktree to make", async () => {
    const server = await startHost({ requestTimeoutMs: 40 });
    const browser = server.browser();
    await pair(server, browser);
    const starting = browser.call<Outcome>("createThread", "POST", { projectID: null, text: "Slow start" });
    await expect.poll(() => server.heard("create").length).toBe(1);
    // A send would have given up by now.
    await new Promise((resolve) => setTimeout(resolve, 120));
    server.hub.handle({ type: "result", id: server.heard("create")[0]?.id ?? "", threadID });
    expect(await starting).toEqual({ ok: true, threadID });
  });

  test("asks the Mac for a model picker, makes a pick in it, and starts a thread on the model picked", async () => {
    const server = await startHost();
    const browser = server.browser();
    const device = await pair(server, browser);
    const projectID = "9B2C3D4E-0000-4000-8000-00000000ABCD";
    const picker: ModelPicker = {
      providers: [{ id: "claude", title: "Claude", logo: "claude", models: [{ id: "claude-opus-5-5", name: "Claude Opus 5.5" }] }],
      choice: { account: "claude", model: "claude-opus-5-5" }, name: "Claude Opus 5.5", chip: { provider: "claude", name: "Opus 5.5" },
    };

    // A thread's picker as the Mac has it, then a pick in it, which the Mac may refuse.
    const opening = browser.call<Outcome>("threadModel", "POST", { threadID: threadID.toLowerCase() });
    await expect.poll(() => server.heard("model").length).toBe(1);
    expect(server.heard("model")[0]).toMatchObject({ threadID, device: device.id });
    expect(server.heard("model")[0]?.change).toBeUndefined();
    server.hub.handle({ type: "result", id: server.heard("model")[0]?.id ?? "", picker });
    expect(await opening).toEqual({ ok: true, picker });

    const picking = browser.call<Outcome>("threadModel", "POST", { threadID, change: { kind: "option", id: "fastMode", value: true } });
    await expect.poll(() => server.heard("model").length).toBe(2);
    expect(server.heard("model")[1]?.change).toEqual({ kind: "option", id: "fastMode", value: true });
    server.hub.handle({ type: "result", id: server.heard("model")[1]?.id ?? "", error: "Model picker is disabled" });
    expect(await picking).toEqual({ ok: false, error: "Model picker is disabled" });

    // A new thread has no place on the Mac yet: its picker is asked for with the choice made so far.
    const choice = { account: "claude", model: "claude-opus-5-5", level: "high", options: { fastMode: true, contextWindow: "1m" } };
    const drafting = browser.call<Outcome>("draftModel", "POST", { projectID: projectID.toLowerCase(), choice, change: { kind: "level", level: "max" } });
    await expect.poll(() => server.heard("draftModel").length).toBe(1);
    expect(server.heard("draftModel")[0]).toMatchObject({ projectID, choice, change: { kind: "level", level: "max" }, device: device.id });
    server.hub.handle({ type: "result", id: server.heard("draftModel")[0]?.id ?? "", picker });
    expect(await drafting).toEqual({ ok: true, picker });
    const starring = browser.call<Outcome>("draftModel", "POST", { projectID: null, change: { kind: "favorite", account: "claude", model: "claude-opus-5-5" } });
    await expect.poll(() => server.heard("draftModel").length).toBe(2);
    expect(server.heard("draftModel")[1]).toMatchObject({ projectID: null, change: { kind: "favorite", account: "claude", model: "claude-opus-5-5" } });
    expect(server.heard("draftModel")[1]?.choice).toBeUndefined();
    server.hub.handle({ type: "result", id: server.heard("draftModel")[1]?.id ?? "", picker });
    await starring;

    // The thread then starts on that choice.
    const starting = browser.call<Outcome>("createThread", "POST", { projectID: null, text: "Go", model: choice });
    await expect.poll(() => server.heard("create").length).toBe(1);
    expect(server.heard("create")[0]).toMatchObject({ projectID: null, text: "Go", model: choice });
    server.hub.handle({ type: "result", id: server.heard("create")[0]?.id ?? "", threadID });
    expect(await starting).toEqual({ ok: true, threadID });

    // What has not the shape of a change or a choice never reaches the Mac.
    const changes = [{ kind: "rename" }, { kind: "model", account: "claude" }, { kind: "favorite", account: "", model: "m" },
      { kind: "level", level: "x".repeat(33) }, { kind: "option", id: "fastMode", value: 1 }, { kind: "option", id: "fastMode" }];
    for (const change of changes) {
      await expect(browser.call("threadModel", "POST", { threadID, change })).rejects.toBeTruthy();
      await expect(browser.call("draftModel", "POST", { projectID: null, change })).rejects.toBeTruthy();
    }
    const many = Object.fromEntries(Array.from({ length: 33 }, (_, index) => [`option${index}`, true]));
    const choices = [{ account: "claude" }, { account: "claude", model: "m", level: 3 }, { account: "claude", model: "m", options: [] },
      { account: "claude", model: "m", options: { fastMode: {} } }, { account: "claude", model: "m", options: many },
      { account: "a".repeat(501), model: "m" }];
    for (const model of choices) {
      await expect(browser.call("createThread", "POST", { projectID: null, text: "x", model })).rejects.toBeTruthy();
      await expect(browser.call("draftModel", "POST", { projectID: null, choice: model })).rejects.toBeTruthy();
    }
    await expect(browser.call("threadModel", "POST", { threadID: "not-a-thread" })).rejects.toBeTruthy();
    await expect(browser.call("draftModel", "POST", { projectID: "not-a-project" })).rejects.toBeTruthy();
    expect(await server.browser().call<Outcome>("threadModel", "POST", { threadID })).toEqual({ ok: false, error: "unpaired" });
    expect(await server.browser().call<Outcome>("draftModel", "POST", { projectID: null })).toEqual({ ok: false, error: "unpaired" });
    expect(server.heard("model")).toHaveLength(2);
    expect(server.heard("draftModel")).toHaveLength(2);
    expect(server.heard("create")).toHaveLength(1);
  });

  test("asks the Mac where a thread can start and for its permissions, makes a pick, and starts the thread where it was picked", async () => {
    const server = await startHost();
    const browser = server.browser();
    const device = await pair(server, browser);
    const projectID = "9B2C3D4E-0000-4000-8000-00000000ABCD";
    const workspace: WorkspacePicker = { choices: [{ id: "local", label: "Current checkout" }, { id: "worktree", label: "New worktree" }], selected: "local" };
    const permission: PermissionPicker = {
      chip: { mode: "auto", label: "Automatic review · Project settings" }, scope: "project", provider: "Claude", project: "tncode",
      modes: [{ id: "supervised", title: "Supervised", summary: "Asks first." }, { id: "auto", title: "Automatic review", summary: "A checker decides." }],
      selected: "auto", base: "Supervised",
    };
    /** Answers the request of `type` the server heard last, as the Mac would. */
    const answer = async (type: "draftWorkspace" | "permission" | "draftPermission" | "create", count: number, result: object) => {
      await expect.poll(() => server.heard(type).length).toBe(count);
      const heard = server.heard(type)[count - 1] as ({ id: string; choice?: unknown; change?: unknown } & Record<string, unknown>) | undefined;
      server.hub.handle({ type: "result", id: heard?.id ?? "", ...result });
      return heard;
    };

    const places = browser.call<Outcome>("draftWorkspace", "POST", { projectID: projectID.toLowerCase() });
    expect(await answer("draftWorkspace", 1, { workspace })).toMatchObject({ projectID, device: device.id });
    expect(await places).toEqual({ ok: true, workspace });

    // A thread's permissions, then a pick, then the way back to the provider's setting.
    const opening = browser.call<Outcome>("threadPermission", "POST", { threadID: threadID.toLowerCase() });
    const opened = await answer("permission", 1, { permission });
    expect(opened).toMatchObject({ threadID, device: device.id });
    expect(opened?.change).toBeUndefined();
    expect(await opening).toEqual({ ok: true, permission });
    const picking = browser.call<Outcome>("threadPermission", "POST", { threadID, change: { mode: "fullAccess" } });
    expect((await answer("permission", 2, { error: "The requested provider does not offer that runtime mode." }))?.change).toEqual({ mode: "fullAccess" });
    expect(await picking).toEqual({ ok: false, error: "The requested provider does not offer that runtime mode." });
    const following = browser.call<Outcome>("threadPermission", "POST", { threadID, change: { mode: null } });
    expect((await answer("permission", 3, { permission }))?.change).toEqual({ mode: null });
    await following;

    // A thread about to start is asked about for its project and the model chosen so far.
    const choice = { account: "claude", model: "claude-opus-5-5" };
    const drafting = browser.call<Outcome>("draftPermission", "POST", { projectID, choice, change: { mode: "supervised" } });
    expect(await answer("draftPermission", 1, { permission })).toMatchObject({ projectID, choice, change: { mode: "supervised" }, device: device.id });
    expect(await drafting).toEqual({ ok: true, permission });
    const scratch = browser.call<Outcome>("draftPermission", "POST", { projectID: null });
    const asked = await answer("draftPermission", 2, { permission });
    expect(asked).toMatchObject({ projectID: null });
    expect(asked?.choice).toBeUndefined();
    expect(asked?.change).toBeUndefined();
    await scratch;

    // The thread starts where it was picked; where nothing was, the Mac is told nothing of it.
    const starting = browser.call<Outcome>("createThread", "POST", { projectID, text: "Go", workspace: "worktree" });
    expect(await answer("create", 1, { threadID })).toMatchObject({ projectID, text: "Go", workspace: "worktree" });
    expect(await starting).toEqual({ ok: true, threadID });
    const plain = browser.call<Outcome>("createThread", "POST", { projectID, text: "Go on" });
    expect((await answer("create", 2, { threadID })) && "workspace" in (server.heard("create")[1] ?? {})).toBe(false);
    await plain;

    // What is no place and no mode never reaches the Mac, and neither does a device that is not paired.
    await expect(browser.call("createThread", "POST", { projectID, text: "x", workspace: "elsewhere" })).rejects.toBeTruthy();
    await expect(browser.call("draftWorkspace", "POST", { projectID: null })).rejects.toBeTruthy();
    await expect(browser.call("draftWorkspace", "POST", { projectID: "not-a-project" })).rejects.toBeTruthy();
    for (const change of [{ mode: "everything" }, { mode: 3 }, {}]) {
      await expect(browser.call("threadPermission", "POST", { threadID, change })).rejects.toBeTruthy();
      await expect(browser.call("draftPermission", "POST", { projectID: null, change })).rejects.toBeTruthy();
    }
    const stranger = server.browser();
    expect(await stranger.call<Outcome>("draftWorkspace", "POST", { projectID })).toEqual({ ok: false, error: "unpaired" });
    expect(await stranger.call<Outcome>("threadPermission", "POST", { threadID, change: { mode: "fullAccess" } })).toEqual({ ok: false, error: "unpaired" });
    expect(await stranger.call<Outcome>("draftPermission", "POST", { projectID: null, change: { mode: "fullAccess" } })).toEqual({ ok: false, error: "unpaired" });
    expect(server.heard("draftWorkspace")).toHaveLength(1);
    expect(server.heard("permission")).toHaveLength(3);
    expect(server.heard("draftPermission")).toHaveLength(2);
    expect(server.heard("create")).toHaveLength(2);
  });

  test("settles, pins and snoozes a thread from its row through the Mac", async () => {
    const server = await startHost();
    const browser = server.browser();
    const device = await pair(server, browser);
    const answer = async (type: "row" | "snoozeOptions" | "snooze", count: number, result: object) => {
      await expect.poll(() => server.heard(type).length).toBe(count);
      const heard = server.heard(type)[count - 1] as ({ id: string } & Record<string, unknown>) | undefined;
      server.hub.handle({ type: "result", id: heard?.id ?? "", ...result });
      return heard;
    };

    const settling = browser.call<Outcome>("rowAction", "POST", { threadID: threadID.toLowerCase(), action: "settle" });
    expect(await answer("row", 1, {})).toMatchObject({ threadID, action: "settle", device: device.id });
    expect(await settling).toEqual({ ok: true });
    const pinning = browser.call<Outcome>("rowAction", "POST", { threadID, action: "pin" });
    expect(await answer("row", 2, { error: "Wait for the active operation to finish." })).toMatchObject({ action: "pin" });
    expect(await pinning).toEqual({ ok: false, error: "Wait for the active operation to finish." });

    // The Snooze menu is the Mac's: its presets, each with when the thread would wake.
    const snoozes = [{ id: "later", label: "Later today", detail: "6:00 PM" }, { id: "tomorrow", label: "Tomorrow", detail: "Sat, Dec 12, 9:00 AM" }];
    const opening = browser.call<Outcome>("snoozeOptions", "POST", { threadID });
    expect(await answer("snoozeOptions", 1, { snoozes })).toMatchObject({ threadID, device: device.id });
    expect(await opening).toEqual({ ok: true, snoozes });
    const snoozing = browser.call<Outcome>("snoozeThread", "POST", { threadID, preset: "tomorrow" });
    expect(await answer("snooze", 1, {})).toMatchObject({ threadID, preset: "tomorrow" });
    expect(await snoozing).toEqual({ ok: true });

    // What is no action and no preset never reaches the Mac, and neither does a device that is not paired.
    for (const action of ["archive", "", 3, undefined]) {
      await expect(browser.call("rowAction", "POST", { threadID, action })).rejects.toBeTruthy();
    }
    await expect(browser.call("rowAction", "POST", { threadID: "not-a-thread", action: "settle" })).rejects.toBeTruthy();
    await expect(browser.call("snoozeThread", "POST", { threadID, preset: "" })).rejects.toBeTruthy();
    await expect(browser.call("snoozeThread", "POST", { threadID, preset: "x".repeat(101) })).rejects.toBeTruthy();
    const stranger = server.browser();
    expect(await stranger.call<Outcome>("rowAction", "POST", { threadID, action: "settle" })).toEqual({ ok: false, error: "unpaired" });
    expect(await stranger.call<Outcome>("snoozeOptions", "POST", { threadID })).toEqual({ ok: false, error: "unpaired" });
    expect(await stranger.call<Outcome>("snoozeThread", "POST", { threadID, preset: "later" })).toEqual({ ok: false, error: "unpaired" });
    expect(server.heard("row")).toHaveLength(2);
    expect(server.heard("snoozeOptions")).toHaveLength(1);
    expect(server.heard("snooze")).toHaveLength(1);
  });

  test("passes the sidebar's layout on as the Mac sent it", async () => {
    const server = await startHost();
    const browser = server.browser();
    await pair(server, browser);
    const list = { grouped: false, multiline: true, machine: { kind: "laptop" as const, label: "MacBook Pro" },
      pinned: [{ id: threadID, title: "Pinned", project: "tncode", pinned: true }],
      active: [{ id: "11111111-1111-4111-8111-111111111111", title: "Next", project: "tncode", provider: "claude" as const,
        pullRequest: { text: "131", state: "open" as const, checks: "passed" as const, label: "PR #131" } }],
      projects: [{ id: "p1", title: "tncode", monogram: "TN", threads: [] }], snoozed: [], settled: [] };
    server.hub.handle({ type: "threads", ...list });
    const stream = await browser.events();
    expect(await stream.next()).toEqual({ event: "threads", data: list });
    await stream.close();
  });

  test("hears the accounts' limits, and asks the Mac to read them again", async () => {
    const server = await startHost();
    const browser = server.browser();
    await pair(server, browser);
    const accounts: AccountLimits[] = [{ id: "claude", title: "Claude · Max", color: "#d97757", outer: "five_hour", inner: "seven_day",
      windows: [{ id: "five_hour", label: "5h", remaining: 72, resetsAt: 1_700_000_800_000 }, { id: "seven_day", label: "Week", remaining: 41 }] }];
    const stream = await browser.events();
    server.hub.handle({ type: "limits", accounts });
    expect(await stream.next()).toEqual({ event: "limits", data: accounts });
    await stream.close();
    // A page opened later starts with what the Mac last said.
    const later = await browser.events();
    expect(await later.next()).toEqual({ event: "limits", data: accounts });
    await later.close();

    const refreshing = browser.call<Outcome>("refreshLimits", "POST");
    await expect.poll(() => server.heard("refreshLimits").length).toBe(1);
    server.hub.handle({ type: "result", id: server.heard("refreshLimits")[0]?.id ?? "" });
    expect(await refreshing).toEqual({ ok: true });
  });

  test("refuses a call from another site even with the device's cookie", async () => {
    const server = await startHost();
    const browser = server.browser();
    await pair(server, browser);
    await expect(browser.call("sendMessage", "POST", { threadID, text: "x" }, { origin: "https://other.example" })).rejects.toBeTruthy();
    await expect(browser.call("sendMessage", "POST", { threadID, text: "x" }, { "sec-fetch-site": "cross-site" })).rejects.toBeTruthy();
    expect(server.heard("send")).toEqual([]);
  });

  test("is cut off when the app removes it, and when it disconnects itself", async () => {
    const server = await startHost();
    const browser = server.browser();
    const device = await pair(server, browser);
    const stream = await browser.events();
    server.hub.handle({ type: "revoke", id: device.id });
    expect(await stream.next()).toEqual({ event: "gone", data: {} });
    expect(await stream.next()).toBeNull();
    expect(await browser.call("getSession", "GET")).toMatchObject({ paired: false });

    const again = server.browser();
    const second = await pair(server, again);
    await again.call("unpairDevice", "POST");
    expect(again.cookie).toBeUndefined();
    expect(server.heard("unpaired")).toEqual([{ type: "unpaired", id: second.id }]);
  });

  test("keeps at most eight pages open", async () => {
    const server = await startHost();
    const browser = server.browser();
    await pair(server, browser);
    const streams = [];
    for (let index = 0; index < 8; index += 1) streams.push(await browser.events());
    expect((await browser.events()).response.status).toBe(503);
    for (const stream of streams) await stream.close();
  });

  test("is told the app saw it, a minute apart at most", async () => {
    const server = await startHost();
    const browser = server.browser();
    await pair(server, browser);
    await browser.call("getSession", "GET");
    await browser.call("getSession", "GET");
    expect(server.heard("seen")).toHaveLength(1);
    server.advance(60_000);
    await browser.call("getSession", "GET");
    expect(server.heard("seen")).toHaveLength(2);
  });
});

test("the address the app serves on counts as the server's own", async () => {
  const server = await startHost();
  server.hub.addLocalPort(4200);
  const response = await server.respond(new Request("http://127.0.0.1:4200/manifest.webmanifest", { headers: { host: "127.0.0.1:4200" } }));
  expect(response.status).toBe(200);
  expect(host).toBe(new URL(origin).host);
});

import { randomBytes } from "node:crypto";
import { existsSync, readFileSync, statSync } from "node:fs";
import { extname, join, normalize, sep } from "node:path";
import { threadIDPattern, type ImageRequest, type PreviewRequest } from "../shared/protocol";
import type { Hub } from "./hub";
import { icon } from "./icon";
import { previewDocument, previewPolicy } from "./preview";
import { runInScope } from "./scope";
import { maxUploadBytes } from "./uploads";

// tncode's door for a paired phone or browser. The server listens on loopback only and is reached through
// `tailscale serve`, which adds HTTPS and names the Tailscale user of each request. Every request passes here
// before the page's own code (the TanStack Start app) sees it.

export const cookieName = "__Host-tncode-remote";
/** The header `tailscale serve` sets on every request it proxies, and removes when a client sends it. */
export const loginHeader = "tailscale-user-login";
/** The longest a browser keeps a cookie. */
const cookieMaxAgeSeconds = 400 * 24 * 60 * 60;
/** A message typed on a phone, with room to spare. */
export const maxBodyBytes = 256 * 1024;
/** Where a device sends a file ahead of the message it goes with. */
export const uploadPath = "/api/upload";

/** The most a request to `path` may carry. */
export function bodyLimit(path: string) {
  return path === uploadPath ? maxUploadBytes : maxBodyBytes;
}

// `__Host-` keeps the cookie to this host over HTTPS; HttpOnly keeps it from the page's scripts; SameSite keeps other
// sites from sending it.
export const sessionCookie = (token: string) =>
  `${cookieName}=${token}; Path=/; Max-Age=${cookieMaxAgeSeconds}; Secure; HttpOnly; SameSite=Strict`;
export const clearedCookie = `${cookieName}=; Path=/; Max-Age=0; Secure; HttpOnly; SameSite=Strict`;

const contentTypes: Record<string, string> = {
  ".js": "text/javascript; charset=utf-8", ".css": "text/css; charset=utf-8", ".json": "application/json",
  ".map": "application/json", ".svg": "image/svg+xml", ".png": "image/png", ".ico": "image/x-icon",
  ".woff2": "font/woff2", ".txt": "text/plain; charset=utf-8", ".webmanifest": "application/manifest+json",
};

export interface GateOptions {
  hub: Hub;
  /** The page and its server functions. */
  app: (request: Request) => Promise<Response> | Response;
  /** The folder of the page's built scripts and styles. */
  clientDir: string;
}

export function createGate({ hub, app, clientDir }: GateOptions) {
  const root = normalize(clientDir);
  const files = new Map<string, { body: Buffer; type: string } | null>();

  function clientFile(path: string) {
    if (files.has(path)) return files.get(path) ?? null;
    let found: { body: Buffer; type: string } | null = null;
    const decoded = decodeURIComponentSafe(path);
    if (decoded === null) return null;
    const file = normalize(join(root, decoded));
    const type = contentTypes[extname(file)];
    if (type && file.startsWith(root + sep) && existsSync(file) && statSync(file).isFile()) {
      found = { body: readFileSync(file), type };
    }
    files.set(path, found);
    return found;
  }

  return async function respond(request: Request): Promise<Response> {
    const config = hub.config;
    if (!config) return json(503, { error: "starting" });
    const headers = request.headers;
    if (!config.hosts.has((headers.get("host") ?? "").toLowerCase())) return json(421, { error: "host" });
    // A page of another site that reaches this server sends its own origin.
    const origin = headers.get("origin");
    if (origin !== null && !config.origins.has(origin)) return json(403, { error: "origin" });
    let url: URL;
    try {
      url = new URL(request.url);
    } catch {
      return json(400, { error: "request" });
    }
    const path = url.pathname;
    const reads = request.method === "GET" || request.method === "HEAD";

    if (reads) {
      const file = staticFile(path, config) ?? clientFile(path);
      if (file) {
        // The scripts and styles carry a hash of their contents in their names; the rest is asked for each time.
        const cache = path.startsWith("/assets/") ? "public, max-age=31536000, immutable" : "no-cache";
        return secure(new Response(request.method === "HEAD" ? null : new Uint8Array(file.body), {
          headers: { "content-type": file.type, "content-length": String(file.body.length), "cache-control": cache },
        }));
      }
    }

    // Only the app's own page calls the server. A browser says where a request comes from, which turns away a
    // page on another machine of the tailnet or another port of this Mac: the cookie counts those as the same site.
    const calls = !reads || path.startsWith("/api/") || path.startsWith("/_serverFn/");
    if (calls) {
      const site = headers.get("sec-fetch-site");
      if (site !== null && site !== "same-origin") return json(403, { error: "origin" });
      if (!reads && origin === null) return json(403, { error: "origin" });
      if (Number(headers.get("content-length") ?? 0) > bodyLimit(path)) return json(413, { error: "body" });
    }

    const japanese = /^\s*ja\b/i.test(headers.get("accept-language") ?? "");
    const login = (headers.get(loginHeader) ?? "").trim();
    // Without it the request did not come through `tailscale serve`, or it came from a tagged device.
    if (!login || login.includes(",")) {
      return calls ? json(403, { error: "tailscale" }) : secure(notThroughTailscale(japanese));
    }
    const token = readCookie(headers.get("cookie"));
    const device = hub.authenticate(login, token);

    if (path === "/api/events") {
      if (!reads) return json(405, { error: "method" });
      if (!device) return json(401, { error: "unpaired" });
      const stream = hub.openStream(device, url.searchParams.get("thread"));
      if (!stream.ok) return json(stream.error === "busy" ? 503 : 400, { error: stream.error });
      return secure(new Response(stream.body, { headers: {
        "content-type": "text/event-stream; charset=utf-8", "cache-control": "no-store", "x-accel-buffering": "no",
      } }));
    }

    if (path === "/api/image") {
      if (request.method !== "GET") return json(405, { error: "method" });
      if (!device) return json(401, { error: "unpaired" });
      const wanted = imageRequest(url);
      if (!wanted) return json(400, { error: "image" });
      const image = await hub.requestFile(device, wanted);
      if (!image.ok) return json(image.status, { error: "image" });
      return secure(new Response(image.body, {
        headers: { "content-type": "image/png", "content-length": String(image.length), "cache-control": "no-store" },
      }));
    }

    if (path === "/api/preview") {
      if (request.method !== "GET") return json(405, { error: "method" });
      if (!device) return json(401, { error: "unpaired" });
      if (headers.get("sec-fetch-site") !== "same-origin" || headers.get("sec-fetch-dest") !== "iframe")
        return json(403, { error: "frame" });
      const wanted = previewRequest(url);
      if (!wanted) return json(400, { error: "preview" });
      const preview = await hub.requestFile(device, wanted);
      if (!preview.ok && preview.status === 401) return json(401, { error: "unpaired" });
      return secure(new Response(previewDocument(preview.ok ? preview.body : null, japanese), {
        status: preview.ok ? 200 : preview.status,
        headers: {
          "content-type": "text/html; charset=utf-8",
          "cross-origin-resource-policy": "same-origin",
          "permissions-policy": "camera=(), microphone=(), geolocation=(), display-capture=(), fullscreen=()",
          "x-dns-prefetch-control": "off",
        },
      }), undefined, true);
    }

    if (path === uploadPath) {
      if (request.method !== "POST") return json(405, { error: "method" });
      if (!device) return json(401, { error: "unpaired" });
      const saved = await hub.uploads.save(device, request.body);
      if (saved.ok) return json(200, { id: saved.id });
      const status = { size: 413, busy: 429, empty: 400, unavailable: 503, failed: 500 }[saved.error];
      return json(status, { error: saved.error });
    }

    const nonce = randomBytes(16).toString("base64");
    const scope = { hub, login, device, token: device ? token : undefined, nonce,
      userAgent: headers.get("user-agent"), japanese };
    let response: Response;
    try {
      response = await runInScope(scope, () => app(request));
    } catch {
      return json(500, { error: "server" });
    }
    return secure(response, nonce);
  };
}

function imageRequest(url: URL): ImageRequest | null {
  const query = url.searchParams;
  if (query.size !== 4 || decodeURIComponentSafe(url.search) === null) return null;
  const threadID = query.get("threadID");
  const messageID = query.get("messageID");
  const size = query.get("size");
  const path = query.get("path");
  const attachmentID = query.get("attachmentID");
  if (!threadID || !threadIDPattern.test(threadID) || !validFileParameter(messageID, 1024)
      || (size !== "thumb" && size !== "full") || (path === null) === (attachmentID === null)) return null;
  const common = { type: "image", threadID, messageID, size } as const;
  if (path !== null) return validFileParameter(path, 4096) ? { ...common, path } : null;
  return attachmentID && threadIDPattern.test(attachmentID) ? { ...common, attachmentID } : null;
}

function previewRequest(url: URL): PreviewRequest | null {
  const query = url.searchParams;
  const threadID = query.get("threadID");
  const messageID = query.get("messageID");
  const kind = query.get("kind");
  if (decodeURIComponentSafe(url.search) === null || !threadID || !threadIDPattern.test(threadID)
      || !validFileParameter(messageID, 1024)) return null;
  const common = { type: "preview", threadID, messageID } as const;
  if (kind === "widget" && query.size === 3) return { ...common, kind };
  const line = query.get("line");
  if (kind !== "visualization" || query.size !== 4 || line === null || !/^\d+$/.test(line)) return null;
  const index = Number(line);
  return Number.isSafeInteger(index) ? { ...common, kind, line: index } : null;
}

function validFileParameter(value: string | null, limit: number): value is string {
  return value !== null && value.length > 0 && Buffer.byteLength(value) <= limit && !/[\u0000-\u001f\u007f]/.test(value);
}

/** What the app answers by itself, whatever the page's build holds: the Home Screen's manifest and icons. */
function staticFile(path: string, config: { appName: string; dev: boolean }) {
  if (path === "/manifest.webmanifest") {
    const background = config.dev ? "#0b1f3a" : "#000000";
    const manifest = {
      name: config.appName, short_name: config.appName, start_url: "/", scope: "/", display: "standalone",
      background_color: background, theme_color: background,
      icons: [{ src: "/icon-180.png", sizes: "180x180", type: "image/png" },
        { src: "/icon-512.png", sizes: "512x512", type: "image/png", purpose: "any maskable" }],
    };
    return { type: "application/manifest+json", body: Buffer.from(JSON.stringify(manifest)) };
  }
  if (path === "/icon-180.png" || path === "/icon-512.png") {
    return { type: "image/png", body: icon(path === "/icon-180.png" ? 180 : 512, config.dev) };
  }
  return null;
}

function decodeURIComponentSafe(path: string) {
  try {
    return decodeURIComponent(path);
  } catch {
    return null;
  }
}

export function readCookie(header: string | null) {
  for (const part of (header ?? "").split(";")) {
    const [name, ...value] = part.trim().split("=");
    if (name === cookieName) return value.join("=");
  }
  return undefined;
}

function json(status: number, body: unknown) {
  return secure(new Response(JSON.stringify(body), {
    status, headers: { "content-type": "application/json", "cache-control": "no-store" },
  }));
}

function notThroughTailscale(japanese: boolean) {
  const [title, detail] = japanese
    ? ["Tailscale 経由で開いてください。", "tncode は、tailnet にログインしたデバイスにだけ応答します。"]
    : ["Open this page through Tailscale.", "tncode only answers a device that is signed in to your tailnet."];
  const page = `<!doctype html><html lang="${japanese ? "ja" : "en"}"><meta charset="utf-8">` +
    `<meta name="viewport" content="width=device-width, initial-scale=1"><title>tncode</title>` +
    `<h1>${title}</h1><p>${detail}</p></html>`;
  return new Response(page, { status: 403, headers: { "content-type": "text/html; charset=utf-8", "cache-control": "no-store" } });
}

function secure(response: Response, nonce?: string, preview = false) {
  const headers = new Headers(response.headers);
  const scripts = nonce ? `'self' 'nonce-${nonce}'` : "'self'";
  headers.set("content-security-policy", preview ? previewPolicy : `default-src 'none'; script-src ${scripts}; style-src 'self'; ` +
    "img-src 'self' data: blob: https:; font-src 'self'; connect-src 'self'; frame-src 'self'; manifest-src 'self'; base-uri 'none'; " +
    "form-action 'none'; frame-ancestors 'none'");
  headers.set("x-content-type-options", "nosniff");
  headers.set("x-frame-options", preview ? "SAMEORIGIN" : "DENY");
  headers.set("referrer-policy", "no-referrer");
  headers.set("cross-origin-opener-policy", "same-origin");
  if (!headers.has("cache-control")) headers.set("cache-control", "no-store");
  return new Response(response.body, { status: response.status, statusText: response.statusText, headers });
}

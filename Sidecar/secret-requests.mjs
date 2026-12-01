import { randomUUID } from "node:crypto";
import { existsSync } from "node:fs";
import { isAbsolute } from "node:path";
import { toolJSON } from "./mcp-server.mjs";

// T3 Code's request_secret with `delivery: "file"`: the user types the value into a card, the app writes it to an
// owner-only file, and the agent gets only the path. The value never reaches this process, the session file or the
// model's context.

const text = (maxLength) => ({ type: "string", minLength: 1, maxLength });
const maxFields = 8;
const fieldSchema = {
  type: "object",
  properties: {
    name: { type: "string", pattern: "^[A-Za-z][A-Za-z0-9_-]{0,63}$", description: "Key of this value in `files`." },
    label: text(120),
    placeholder: text(200),
    secret: { type: "boolean", description: "false shows the typed value, e.g. an email." },
  },
  required: ["name", "label"],
  additionalProperties: false,
};

// T3 Code's SECRET_REQUEST_UNSAVED_NOTE: what the agent reads when the card ends without a secret.
const unsavedNotes = {
  declined: "The user declined. Don't ask for it in chat or another way; say what's blocked and go on without it.",
  cancelled: "The card closed with the run. Ask again only if the secret is still needed.",
  timed_out: "No answer in time. Don't ask in chat; ask again only if it is still needed.",
  busy: "Another card is waiting for the user. Ask again after it ends.",
};

// The transcript line a card leaves behind, as T3 Code's work log keeps the request with its outcome.
const endNotices = { saved: "secretSaved", declined: "secretDeclined" };

function pageURL(value) {
  if (value === undefined) return;
  try {
    const url = new URL(value);
    return (url.protocol === "https:" || url.protocol === "http:") && url.host ? url.href : undefined;
  } catch {}
}

export function createSecretRequests({ threadID, currentTurn, emit, redact, timeout = 600_000 }) {
  let pending;

  function settle(status, result) {
    const request = pending;
    if (!request) return;
    pending = undefined;
    clearTimeout(request.timer);
    request.resolve(result ?? { status, note: unsavedNotes[status] });
    // A card that ran out of time ends like a closed one; the turn goes on.
    emit({ type: "agentQuestionEnded", scope: request.scope, status: status === "saved" ? "answered" : status === "declined" ? "declined" : "cancelled" });
    emit({ type: "notice", level: "info", code: endNotices[status] ?? "secretEnded", text: request.card.label });
  }

  return {
    /** An MCP tool of tncode's server (mcp-server.mjs). */
    tool: {
      name: "request_secret",
      title: "Request secret",
      description: "Ask for secrets in a private card, one value per single-line input; never combine values in one. " +
        "Use it for a login, token, PIN, pairing code or sudo password only the user can give, never a chat ask. " +
        "Open it, don't offer it. Returns `file`, or `files` by field name: owner-only files holding the values. " +
        "Read a file only inside the command that needs it, e.g. `adb pair <ip:port> \"$(cat <file>)\"` or " +
        "`sudo -S -p '' <cmd> < <file>`; never print it or copy the value elsewhere. Sign-in link: `url`.",
      inputSchema: {
        type: "object",
        properties: {
          label: { ...text(120), description: "What the value is, e.g. \"sudo password\"." },
          reason: { ...text(1000), description: "Why it is needed." },
          placeholder: text(200),
          url: { type: "string", maxLength: 2000, description: "An http(s) sign-in or setup page, shown as a button." },
          fields: { type: "array", items: fieldSchema, minItems: 1, maxItems: maxFields,
            description: "Several values in one card, e.g. email and password." },
        },
        required: ["label", "reason"],
        additionalProperties: false,
      },
      annotations: { readOnlyHint: false, destructiveHint: false },
      async call(args, { signal } = {}) {
        const turnID = currentTurn();
        if (!turnID || signal?.aborted) return toolJSON({ status: "cancelled", note: unsavedNotes.cancelled });
        if (pending) return toolJSON({ status: "cancelled", note: unsavedNotes.busy });
        const names = new Set();
        const fields = args.fields?.map(({ name, label, placeholder, secret }) => {
          if (names.has(name)) throw new Error(`Field names must differ: ${name} appears twice.`);
          names.add(name);
          return { name, label: redact(label), placeholder: placeholder && redact(placeholder), secret: secret !== false };
        });
        const card = {
          label: redact(args.label),
          reason: redact(args.reason),
          placeholder: args.placeholder && redact(args.placeholder),
          url: pageURL(args.url),
          fields,
        };
        const scope = { threadID, turnID, requestID: randomUUID().toUpperCase() };
        const abort = () => {
          if (pending?.scope === scope) settle("cancelled");
        };
        const result = await new Promise((resolve) => {
          const timer = setTimeout(() => {
            if (pending?.scope === scope) settle("timed_out");
          }, timeout);
          pending = { scope, card, resolve, timer };
          signal?.addEventListener("abort", abort, { once: true });
          emit({ type: "agentQuestion", scope, secret: card });
        }).finally(() => signal?.removeEventListener("abort", abort));
        return toolJSON(currentTurn() === turnID && !signal?.aborted ? result
          : { status: "cancelled", note: unsavedNotes.cancelled });
      },
    },

    /** The app's answer: the files it wrote, in field order, or a decline. Answers for other cards are ignored. */
    respond({ scope, decision, files }) {
      const request = pending;
      if (!request || scope?.requestID !== request.scope.requestID || scope.threadID !== threadID ||
          scope.turnID !== request.scope.turnID || currentTurn() !== scope.turnID) return;
      if (decision === "decline") {
        settle("declined");
        return;
      }
      const fields = request.card.fields;
      const valid = decision === "save" && Array.isArray(files) && files.length === (fields?.length ?? 1) &&
        files.every((file) => typeof file === "string" && isAbsolute(file) && !file.includes("\0") && existsSync(file));
      if (!valid) {
        emit({ type: "agentQuestionRejected", scope: request.scope });
        return;
      }
      settle("saved", fields
        ? { status: "saved", files: Object.fromEntries(fields.map(({ name }, index) => [name, files[index]])) }
        : { status: "saved", file: files[0] });
    },

    cancel() { settle("cancelled"); },
  };
}

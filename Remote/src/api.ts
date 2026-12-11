import { createIsomorphicFn, createServerFn } from "@tanstack/react-start";
import { setResponseHeader } from "@tanstack/react-start/server";
import { clearedCookie, sessionCookie } from "./host/gate";
import { requestScope } from "./host/scope";
import { maxFilesPerMessage, threadIDPattern, type ModelChange, type ModelChoice, type OptionValue, type Outcome,
  type PermissionChange, type PermissionMode, type RowAction, type Upload, type WorkspaceChoice } from "./shared/protocol";

// What the page asks the server. Each runs behind the gate, which named the Tailscale account and the paired
// device of the request; anything that reads or changes a thread refuses a request without a paired device.

export interface Session {
  paired: boolean;
  /** The name Settings lists this device under. */
  device: string | null;
  appName: string;
  dev: boolean;
  japanese: boolean;
}

export const getSession = createServerFn().handler((): Session => {
  const { hub, device, token, japanese } = requestScope();
  // Each visit pushes the cookie's end out again.
  if (device && token) setResponseHeader("set-cookie", sessionCookie(token));
  return { paired: Boolean(device), device: device?.name ?? null, appName: hub.config?.appName ?? "tncode",
    dev: hub.config?.dev ?? false, japanese };
});

export type PairResult = { ok: true } | { ok: false; error: "code"; remaining: number } | { ok: false; error: "closed" };

export const pairDevice = createServerFn({ method: "POST" })
  .validator((data: { code: string }) => ({ code: String(data?.code ?? "").slice(0, 32) }))
  .handler(({ data }): PairResult => {
    const { hub, login, userAgent } = requestScope();
    const outcome = hub.pair(login, data.code, userAgent);
    if (!outcome.ok) return outcome;
    setResponseHeader("set-cookie", sessionCookie(outcome.token));
    return { ok: true };
  });

export const unpairDevice = createServerFn({ method: "POST" }).handler(() => {
  const { hub, device } = requestScope();
  if (device) hub.unpair(device);
  setResponseHeader("set-cookie", clearedCookie);
  return { ok: true as const };
});

const thread = (value: unknown) => {
  const id = String(value ?? "");
  if (!threadIDPattern.test(id)) throw new Error("thread");
  return id;
};

/** The files a message names: the names the server keeps them under, and their own. */
const uploads = (value: unknown): Upload[] => {
  if (value === undefined || value === null) return [];
  if (!Array.isArray(value) || value.length > maxFilesPerMessage) throw new Error("attachments");
  return value.map((file: { id?: unknown; name?: unknown }) => ({ id: String(file?.id ?? ""), name: String(file?.name ?? "").slice(0, 255) }));
};

/** The key a page made for a message, so that asking again for the same message does not send it again. */
const messageKey = (value: unknown): string | null => {
  const key = String(value ?? "");
  return threadIDPattern.test(key) ? key.toLowerCase() : null;
};

/** A name in a model choice: an account, a model, a level or an option, as the Mac gave it to the page. */
const name = (value: unknown, max = 500) => {
  if (typeof value !== "string" || value === "" || value.length > max) throw new Error("model");
  return value;
};

const optionValue = (value: unknown): OptionValue => (typeof value === "boolean" ? value : name(value));

/** The model a page chose, in the shape the Mac reads. What each part may be is the Mac's to say. */
const modelChoice = (value: unknown): ModelChoice | undefined => {
  if (value === undefined || value === null) return undefined;
  const given = value as { account?: unknown; model?: unknown; level?: unknown; options?: unknown };
  const chosen = given.options ?? {};
  if (typeof chosen !== "object" || Array.isArray(chosen)) throw new Error("model");
  const entries = Object.entries(chosen);
  if (entries.length > 32) throw new Error("model");
  return { account: name(given.account), model: name(given.model),
    ...(given.level === undefined || given.level === null ? {} : { level: name(given.level, 32) }),
    ...(entries.length > 0 ? { options: Object.fromEntries(entries.map(([id, picked]) => [name(id), optionValue(picked)])) } : {}) };
};

const modelChange = (value: unknown): ModelChange | undefined => {
  if (value === undefined || value === null) return undefined;
  const given = value as { kind?: unknown; account?: unknown; model?: unknown; level?: unknown; id?: unknown; value?: unknown };
  switch (given.kind) {
    case "model": case "favorite": return { kind: given.kind, account: name(given.account), model: name(given.model) };
    case "level": return { kind: "level", level: name(given.level, 32) };
    case "option": return { kind: "option", id: name(given.id), value: optionValue(given.value) };
    default: throw new Error("model");
  }
};

const project = (value: unknown) => (value === null || value === undefined ? null : thread(value));

const workspaces: readonly string[] = ["local", "worktree", "previous"] satisfies WorkspaceChoice[];

/** Where a page chose to start a thread. Whether the project has such a place is the Mac's to say. */
const workspaceChoice = (value: unknown): WorkspaceChoice | undefined => {
  if (value === undefined || value === null) return undefined;
  if (typeof value !== "string" || !workspaces.includes(value)) throw new Error("workspace");
  return value as WorkspaceChoice;
};

const permissionModes: readonly string[] = ["supervised", "autoAcceptEdits", "auto", "fullAccess"] satisfies PermissionMode[];

/** A pick in the permissions sheet. Whether the thread's provider offers the mode is the Mac's to say. */
const permissionChange = (value: unknown): PermissionChange | undefined => {
  if (value === undefined || value === null) return undefined;
  const mode = (value as { mode?: unknown }).mode;
  if (mode === null) return { mode: null };
  if (typeof mode !== "string" || !permissionModes.includes(mode)) throw new Error("permission");
  return { mode: mode as PermissionMode };
};

/**
 * Sends a message with its files to the app, once for its key (`hub.once`). The files leave the server when the
 * app took them, even if the page had stopped waiting by then.
 */
function deliver(text: string, attachments: Upload[], key: string | null,
  ask: (files: Upload[] | undefined) => { type: "send"; threadID: string; text: string; attachments?: Upload[] }
    | { type: "create"; projectID: string | null; text: string; attachments?: Upload[]; model?: ModelChoice; workspace?: WorkspaceChoice }): Promise<Outcome> {
  const { hub, device } = requestScope();
  if (!device) return Promise.resolve({ ok: false, error: "unpaired" });
  if (text.trim() === "" && attachments.length === 0) return Promise.resolve({ ok: false, error: "empty" });
  const slow = attachments.length > 0 || ask(undefined).type === "create";
  return hub.once(device, key, { slow }, async () => {
    const files = hub.uploads.owned(device, attachments);
    if (!files) return { ok: false, error: "attachment" };
    const outcome = await hub.request(device, ask(files.length > 0 ? files : undefined), { patient: true });
    if (outcome.ok) hub.uploads.release(device, files.map((file) => file.id));
    return outcome;
  });
}

export const sendMessage = createServerFn({ method: "POST" })
  .validator((data: { threadID: string; text: string; attachments?: Upload[]; key?: string }) => ({
    threadID: thread(data?.threadID), text: String(data?.text ?? ""), attachments: uploads(data?.attachments),
    key: messageKey(data?.key),
  }))
  .handler(({ data }): Promise<Outcome> =>
    deliver(data.text, data.attachments, data.key, (attachments) => ({ type: "send", threadID: data.threadID, text: data.text, attachments })));

/**
 * Starts a thread with its first message: in a project, or without one (`projectID` null), on the model chosen in
 * its picker, if one was, and where the page chose to start it, if it chose.
 */
export const createThread = createServerFn({ method: "POST" })
  .validator((data: { projectID: string | null; text: string; attachments?: Upload[]; key?: string; model?: ModelChoice;
    workspace?: WorkspaceChoice }) => ({
    projectID: project(data?.projectID), text: String(data?.text ?? ""), attachments: uploads(data?.attachments),
    key: messageKey(data?.key), model: modelChoice(data?.model), workspace: workspaceChoice(data?.workspace),
  }))
  .handler(({ data }): Promise<Outcome> =>
    deliver(data.text, data.attachments, data.key, (attachments) => ({ type: "create", projectID: data.projectID, text: data.text,
      attachments, ...(data.model ? { model: data.model } : {}), ...(data.workspace ? { workspace: data.workspace } : {}) })));

/** Where a thread about to start in the project can run, and where New thread starts there. */
export const draftWorkspace = createServerFn({ method: "POST" })
  .validator((data: { projectID: string }) => ({ projectID: thread(data?.projectID) }))
  .handler(({ data }): Promise<Outcome> => {
    const { hub, device } = requestScope();
    if (!device) return Promise.resolve({ ok: false, error: "unpaired" });
    return hub.request(device, { type: "draftWorkspace", projectID: data.projectID });
  });

/** A thread's permissions, after `change` if the device picked a mode: the Mac saves it in the setting the mode comes from. */
export const threadPermission = createServerFn({ method: "POST" })
  .validator((data: { threadID: string; change?: PermissionChange }) => ({
    threadID: thread(data?.threadID), change: permissionChange(data?.change),
  }))
  .handler(({ data }): Promise<Outcome> => {
    const { hub, device } = requestScope();
    if (!device) return Promise.resolve({ ok: false, error: "unpaired" });
    return hub.request(device, { type: "permission", threadID: data.threadID, ...(data.change ? { change: data.change } : {}) });
  });

/** The same for a thread about to start on `choice`, or on the model New thread starts on. */
export const draftPermission = createServerFn({ method: "POST" })
  .validator((data: { projectID: string | null; choice?: ModelChoice; change?: PermissionChange }) => ({
    projectID: project(data?.projectID), choice: modelChoice(data?.choice), change: permissionChange(data?.change),
  }))
  .handler(({ data }): Promise<Outcome> => {
    const { hub, device } = requestScope();
    if (!device) return Promise.resolve({ ok: false, error: "unpaired" });
    return hub.request(device, { type: "draftPermission", projectID: data.projectID, ...(data.choice ? { choice: data.choice } : {}),
      ...(data.change ? { change: data.change } : {}) });
  });

/** A thread's model picker, after `change` if the device made one in it: the Mac saves a pick as its own picker does. */
export const threadModel = createServerFn({ method: "POST" })
  .validator((data: { threadID: string; change?: ModelChange }) => ({ threadID: thread(data?.threadID), change: modelChange(data?.change) }))
  .handler(({ data }): Promise<Outcome> => {
    const { hub, device } = requestScope();
    if (!device) return Promise.resolve({ ok: false, error: "unpaired" });
    return hub.request(device, { type: "model", threadID: data.threadID, ...(data.change ? { change: data.change } : {}) });
  });

/**
 * The model picker of a thread about to start, for the `choice` made so far, after `change`. The Mac keeps nothing
 * of it but a star: the page hands the picker's choice to `createThread`.
 */
export const draftModel = createServerFn({ method: "POST" })
  .validator((data: { projectID: string | null; choice?: ModelChoice; change?: ModelChange }) => ({
    projectID: project(data?.projectID), choice: modelChoice(data?.choice), change: modelChange(data?.change),
  }))
  .handler(({ data }): Promise<Outcome> => {
    const { hub, device } = requestScope();
    if (!device) return Promise.resolve({ ok: false, error: "unpaired" });
    return hub.request(device, { type: "draftModel", projectID: data.projectID, ...(data.choice ? { choice: data.choice } : {}),
      ...(data.change ? { change: data.change } : {}) });
  });

const rowActions: readonly string[] = ["settle", "unsettle", "pin", "unpin", "wake", "dismissWoke"] satisfies RowAction[];

/** Settles, pins or wakes a thread from its row in the list, or undoes one of those, as the Mac sidebar's row controls do. */
export const rowAction = createServerFn({ method: "POST" })
  .validator((data: { threadID: string; action: RowAction }) => {
    if (typeof data?.action !== "string" || !rowActions.includes(data.action)) throw new Error("action");
    return { threadID: thread(data?.threadID), action: data.action };
  })
  .handler(({ data }): Promise<Outcome> => {
    const { hub, device } = requestScope();
    if (!device) return Promise.resolve({ ok: false, error: "unpaired" });
    return hub.request(device, { type: "row", threadID: data.threadID, action: data.action });
  });

/** A thread's Snooze menu: the Mac's presets, each with the time the thread would wake. */
export const snoozeOptions = createServerFn({ method: "POST" })
  .validator((data: { threadID: string }) => ({ threadID: thread(data?.threadID) }))
  .handler(({ data }): Promise<Outcome> => {
    const { hub, device } = requestScope();
    if (!device) return Promise.resolve({ ok: false, error: "unpaired" });
    return hub.request(device, { type: "snoozeOptions", threadID: data.threadID });
  });

/** Snoozes a thread until the preset picked in its Snooze menu. Whether the Mac still has that preset is the Mac's to say. */
export const snoozeThread = createServerFn({ method: "POST" })
  .validator((data: { threadID: string; preset: string }) => ({ threadID: thread(data?.threadID), preset: name(data?.preset, 100) }))
  .handler(({ data }): Promise<Outcome> => {
    const { hub, device } = requestScope();
    if (!device) return Promise.resolve({ ok: false, error: "unpaired" });
    return hub.request(device, { type: "snooze", threadID: data.threadID, preset: data.preset });
  });

/** The device took a file back before sending it. */
export const discardUpload = createServerFn({ method: "POST" })
  .validator((data: { id: string }) => ({ id: String(data?.id ?? "").slice(0, 64) }))
  .handler(({ data }) => {
    const { hub, device } = requestScope();
    if (device) hub.uploads.release(device, [data.id]);
    return { ok: true as const };
  });

/** The device opened the limits: the Mac reads them again, as it does when its own are opened. */
export const refreshLimits = createServerFn({ method: "POST" }).handler((): Promise<Outcome> => {
  const { hub, device } = requestScope();
  if (!device) return Promise.resolve({ ok: false, error: "unpaired" });
  return hub.request(device, { type: "refreshLimits" });
});

export const stopTurn = createServerFn({ method: "POST" })
  .validator((data: { threadID: string }) => ({ threadID: thread(data?.threadID) }))
  .handler(({ data }): Promise<Outcome> => {
    const { hub, device } = requestScope();
    if (!device) return Promise.resolve({ ok: false, error: "unpaired" });
    return hub.request(device, { type: "stop", threadID: data.threadID });
  });

export const answerApproval = createServerFn({ method: "POST" })
  .validator((data: { threadID: string; approvalID: string; approve: boolean }) => ({
    threadID: thread(data?.threadID), approvalID: String(data?.approvalID ?? "").slice(0, 200), approve: data?.approve === true,
  }))
  .handler(({ data }): Promise<Outcome> => {
    const { hub, device } = requestScope();
    if (!device) return Promise.resolve({ ok: false, error: "unpaired" });
    return hub.request(device, { type: "approval", ...data });
  });

/** The response's script nonce while the server renders the page; the browser has no use for it. */
export const scriptNonce = createIsomorphicFn()
  .server((): string | undefined => requestScope().nonce)
  .client((): string | undefined => undefined);

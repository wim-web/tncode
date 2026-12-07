import { randomInt } from "node:crypto";
import { closeSync, mkdirSync, openSync } from "node:fs";
import { isAbsolute, join } from "node:path";
import { createInterface } from "node:readline";

// Pi's own choice between its browser callback and a code the user copies, answered from the app's button.
const codeMethods = new Map([["openai-codex", "device_code"], ["anthropic", "copy_code"]]);
const providerID = /^[a-z0-9][a-z0-9-]{0,63}$/;

async function builtinProvider(id) {
  if (typeof id !== "string" || !providerID.test(id)) return;
  const { builtinProviders } = await import("@earendil-works/pi-ai/providers/all");
  return builtinProviders().find((provider) => provider.id === id);
}

function apiKeyCredential(credential) {
  if (credential?.type !== "api_key") return;
  const { key, env } = credential;
  if (key !== undefined && (typeof key !== "string" || !key)) return;
  if (env !== undefined && (!env || typeof env !== "object" || Array.isArray(env) ||
      Object.entries(env).some(([name, value]) => !/^[A-Z][A-Z0-9_]{0,127}$/.test(name) || typeof value !== "string"))) return;
  // Amazon Bedrock's "Existing AWS credential chain" saves neither: Pi resolves the AWS chain when it runs.
  return { key, env };
}

const input = createInterface({ input: process.stdin, crlfDelay: Infinity });
const controller = new AbortController();
const { signal } = controller;
let started = false;
let finished = false;
let nextPromptID = randomInt(2 ** 46);
let pending;

function emit(step, fields = {}, flushed) {
  process.stdout.write(JSON.stringify({ type: "login", step, ...fields }) + "\n", flushed);
}

function finish(error) {
  if (finished) return;
  finished = true;
  input.close();
  // This is a single-use process. Exit after flushing IPC even if a browser kept a callback connection open.
  emit(error ? "error" : "complete", error ? { message: error } : {}, () => process.exit(0));
}

function cancel() {
  if (finished) return;
  controller.abort();
  if (!started) finish("cancelled");
}

function present(prompt) {
  const promptSignal = prompt.signal ? AbortSignal.any([signal, prompt.signal]) : signal;
  promptSignal.throwIfAborted();
  const id = ++nextPromptID;
  const options = prompt.options?.map(({ id, label }) => ({ id, label }));
  return new Promise((resolve, reject) => {
    function dismiss() {
      pending = undefined;
      promptSignal.removeEventListener("abort", abort);
      emit("dismissPrompt", { id });
    }
    function abort() {
      dismiss();
      reject(promptSignal.reason);
    }
    pending = {
      id,
      answer(value) {
        if (options && !options.some((option) => option.id === value)) return;
        dismiss();
        resolve(value);
      },
    };
    promptSignal.addEventListener("abort", abort, { once: true });
    emit("prompt", { id, kind: prompt.type, message: prompt.message, placeholder: prompt.placeholder, options });
  });
}

function notify(event) {
  signal.throwIfAborted();
  switch (event.type) {
    case "info": {
      const links = event.links?.flatMap(({ url, label }) => {
        try {
          const link = new URL(url);
          return link.protocol === "https:" && !link.username && !link.password ? [{ url: link.href, label }] : [];
        } catch { return []; }
      });
      emit("info", { message: event.message, links: links?.length ? links : undefined });
      break;
    }
    case "auth_url":
      emit("browser", { url: event.url });
      break;
    case "device_code": {
      const url = new URL(event.verificationUri);
      if (url.protocol !== "https:" || url.username || url.password ||
          typeof event.userCode !== "string" || !/^[A-Z0-9-]{4,32}$/i.test(event.userCode)) {
        throw new Error("Invalid device verification details");
      }
      emit("device", { url: url.href, code: event.userCode });
      break;
    }
    case "progress":
      emit("progress");
      break;
  }
}

async function login({ provider: id, method, auth = "oauth" }) {
  if (auth !== "oauth" && auth !== "apiKey") return finish("invalid_request");
  const provider = await builtinProvider(id);
  const code = auth === "oauth" ? codeMethods.get(id) : undefined;
  if (!(auth === "oauth" ? provider?.auth?.oauth?.login : provider?.auth?.apiKey?.login)) {
    return finish("unsupported_provider");
  }
  if (method !== undefined && (auth !== "oauth" || (method !== "browser" && (method !== "code" || !code)))) {
    return finish("invalid_request");
  }
  if (auth === "apiKey") return apiKeyLogin(provider);
  const loginDir = process.env.TNCODE_LOGIN_DIR;
  if (!loginDir || !isAbsolute(loginDir)) return finish("missing_login_directory");
  const authPath = join(loginDir, "auth.json");

  let storeFailed = false;
  try {
    // Native sign-in uses the SDK's local browser callback even when launched from a shell with Pi settings.
    process.env.PI_OAUTH_CALLBACK_HOST = "127.0.0.1";
    // Pi 1.6.1 keeps its file backend internal to the coding-agent package.
    const sdk = import.meta.resolve("@earendil-works/pi-coding-agent");
    const [{ createModels }, { FileAuthStorageBackend }] = await Promise.all([
      import("@earendil-works/pi-ai/models"),
      import(new URL("./core/auth-storage.js", sdk)),
    ]);
    const models = createModels({
      credentials: {
        async modify(id, update, options) {
          const credential = await update();
          if (credential?.type !== "oauth" || typeof credential.access !== "string" || !credential.access ||
              typeof credential.refresh !== "string" || !credential.refresh || !Number.isFinite(credential.expires)) {
            throw new Error("Invalid OAuth credential");
          }
          try {
            signal.throwIfAborted();
            mkdirSync(loginDir, { recursive: true, mode: 0o700 });
            // Create an empty file exclusively so simultaneous first-time sign-ins share the SDK's lock.
            try { closeSync(openSync(authPath, "wx", 0o600)); }
            catch (error) { if (error.code !== "EEXIST") throw error; }
            return await new FileAuthStorageBackend(authPath).withLockAsync((current) => {
              const data = JSON.parse(current?.replace(/^\uFEFF/, "") || "{}");
              if (!data || typeof data !== "object" || Array.isArray(data)) throw new Error("Invalid auth store");
              return { result: credential, next: JSON.stringify({ ...data, [id]: credential }, null, 2) };
            }, options);
          } catch (error) {
            storeFailed = true;
            throw error;
          }
        },
      },
    });
    models.setProvider(provider);
    await models.login(id, "oauth", {
      signal,
      async prompt(prompt) {
        signal.throwIfAborted();
        if (code && prompt.type === "select" && prompt.options.length === 2 &&
            prompt.options.some(({ id }) => id === "browser") && prompt.options.some(({ id }) => id === code)) {
          return method === "code" ? code : "browser";
        }
        return present(prompt);
      },
      notify,
    }, { agentName: "tncode" });
    finish();
  } catch (error) {
    const busy = error?.code === "EADDRINUSE" || /^Port \d+ is in use\b/.test(error?.message ?? "");
    finish(signal.aborted ? "cancelled" : storeFailed ? "credential_store_failed" : busy ? "callback_unavailable" : "login_failed");
  }
}

// Pi's API-key entry asks what the provider needs (a key, or for Amazon Bedrock and others a profile or account
// fields). The app keeps the result in the Keychain, so it goes back over IPC instead of into Pi's auth file.
async function apiKeyLogin(provider) {
  try {
    const { createModels } = await import("@earendil-works/pi-ai/models");
    const models = createModels({
      credentials: {
        async modify(_id, update) {
          const credential = apiKeyCredential(await update());
          if (!credential) throw new Error("Invalid API key credential");
          signal.throwIfAborted();
          emit("credential", credential);
          return { type: "api_key", ...credential };
        },
      },
    });
    models.setProvider(provider);
    await models.login(provider.id, "api_key", {
      signal,
      async prompt(prompt) {
        signal.throwIfAborted();
        return present(prompt);
      },
      notify,
    });
    finish();
  } catch {
    finish(signal.aborted ? "cancelled" : "login_failed");
  }
}

input.on("line", (line) => {
  if (finished || signal.aborted) return;
  let command;
  try { command = JSON.parse(line); }
  catch {
    if (!started) finish("invalid_request");
    return;
  }
  if (command?.type === "cancel") return cancel();
  if (command?.type === "answer" && pending && command.id === pending.id && typeof command.value === "string") {
    pending.answer(command.value);
  } else if (!started) {
    if (command?.type !== "login") return finish("invalid_request");
    started = true;
    void login(command);
  }
});
input.on("close", cancel);
process.stdin.on("error", cancel);
input.on("error", cancel);
process.stdout.on("error", cancel);
process.on("SIGTERM", cancel);
process.on("SIGINT", cancel);

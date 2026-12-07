// Lists the providers the bundled Pi can use, so Settings › Providers offers every one of them without a list kept in
// the app. A single-use helper: it takes one `catalog` request on stdin, writes one `catalog` line, then exits.
import { createInterface } from "node:readline";
import { offeredThinkingLevels } from "./pi-models.mjs";

// Pi's API-key entries mostly ask for one secret. Those keep the app's key field; the others (Amazon Bedrock,
// Google Vertex, Cloudflare and so on) run Pi's own questions in login.mjs.
async function asksOnlyForKey(apiKey) {
  const controller = new AbortController();
  let prompts = 0;
  let notified = false;
  try {
    const credential = await Promise.race([
      apiKey.login({
        signal: controller.signal,
        async prompt(prompt) {
          prompts += 1;
          if (prompts > 1 || prompt.type !== "secret") throw new Error("Pi asks more than a key");
          return "tncode-catalog-probe";
        },
        notify() { notified = true; },
      }),
      new Promise((_, reject) => setTimeout(() => reject(new Error("timeout")), 2_000).unref()),
    ]);
    return prompts === 1 && !notified && credential?.type === "api_key" &&
      credential.key === "tncode-catalog-probe" && credential.env === undefined;
  } catch {
    return false;
  } finally {
    controller.abort();
  }
}

async function piCatalog() {
  const { builtinProviders } = await import("@earendil-works/pi-ai/providers/all");
  // Pi 1.6.1 keeps the model it starts each provider on inside the coding-agent package.
  const sdk = import.meta.resolve("@earendil-works/pi-coding-agent");
  const { defaultModelPerProvider } = await import(new URL("./core/model-resolver.js", sdk));
  return Promise.all(builtinProviders().map(async (provider) => {
    const { oauth, apiKey } = provider.auth ?? {};
    const models = (provider.getModels?.() ?? []).map((model) => {
      const levels = offeredThinkingLevels(model);
      return {
        id: model.id,
        name: model.name || model.id,
        levels: levels.length ? levels : undefined,
        images: model.input?.includes("image") || undefined,
      };
    });
    const defaultModel = defaultModelPerProvider[provider.id];
    return {
      id: provider.id,
      name: provider.name || provider.id,
      oauth: oauth?.login ? { name: oauth.name || provider.name } : undefined,
      apiKey: apiKey?.login ? { name: apiKey.name || provider.name, keyOnly: await asksOnlyForKey(apiKey) } : undefined,
      defaultModel: models.some(({ id }) => id === defaultModel) ? defaultModel : models[0]?.id,
      models,
    };
  }));
}

async function main() {
  const emit = (event) => process.stdout.write(JSON.stringify(event) + "\n");
  const input = createInterface({ input: process.stdin, crlfDelay: Infinity });
  let request;
  for await (const line of input) {
    try { request = JSON.parse(line); } catch {}
    break;
  }
  input.close();
  if (request?.type !== "catalog") {
    emit({ type: "catalog", error: "invalid_request" });
  } else {
    try {
      emit({ type: "catalog", providers: await piCatalog() });
    } catch {
      emit({ type: "catalog", error: "unavailable" });
    }
  }
  process.stdout.end(() => process.exit(0));
}

await main();

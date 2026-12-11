import { AsyncLocalStorage } from "node:async_hooks";
import type { Device } from "../shared/protocol";
import type { Hub } from "./hub";

/** What the gate learned about the request being answered, for the server functions and routes it reaches. */
export interface RequestScope {
  hub: Hub;
  /** The Tailscale account `tailscale serve` named for the request. */
  login: string;
  /** The paired device, when the request carries its cookie. */
  device: Device | undefined;
  /** The device's cookie, to renew it. */
  token: string | undefined;
  /** Allows the page's own inline scripts under the response's content security policy. */
  nonce: string;
  userAgent: string | null;
  japanese: boolean;
}

// One store for the process, however many copies of this module a bundler or a test runner makes.
const key = Symbol.for("tncode.remote.scope");
const shared = globalThis as { [key]?: AsyncLocalStorage<RequestScope> };
const storage = (shared[key] ??= new AsyncLocalStorage<RequestScope>());

export function runInScope<T>(scope: RequestScope, work: () => T): T {
  return storage.run(scope, work);
}

export function requestScope(): RequestScope {
  const scope = storage.getStore();
  if (!scope) throw new Error("This request did not come through the gate.");
  return scope;
}

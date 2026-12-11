import { createRouter } from "@tanstack/react-router";
import { scriptNonce } from "./api";
import { routeTree } from "./routeTree.gen";

export function getRouter() {
  return createRouter({ routeTree, scrollRestoration: true, defaultPreload: false, ssr: { nonce: scriptNonce() } });
}

declare module "@tanstack/react-router" {
  interface Register {
    router: ReturnType<typeof getRouter>;
  }
}

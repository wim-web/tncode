import { defineConfig } from "vitest/config";

// The tests run the server's own modules and the built page (dist), not the dev server: `npm test` builds first.
export default defineConfig({
  test: {
    include: ["test/**/*.test.{ts,tsx}"],
    server: { deps: { external: [/\/dist\/server\//] } },
  },
});

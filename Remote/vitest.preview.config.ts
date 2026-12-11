import { defineConfig } from "vitest/config";

// Not a test run: writes the screens as still pages (preview/pages.preview.tsx).
export default defineConfig({ test: { include: ["preview/**/*.preview.tsx"] } });

import handler, { createServerEntry } from "@tanstack/react-start/server-entry";
import { startHost, startedAs } from "./host/main";

export default createServerEntry({ fetch: (request, opts) => handler.fetch(request, opts) });

// The built file is also the process the app runs: dist/server/server.js.
if (startedAs(import.meta.url)) startHost(import.meta.url, (request) => handler.fetch(request));

import { realpathSync } from "node:fs";
import type { Server } from "node:http";
import type { AddressInfo } from "node:net";
import { dirname, join } from "node:path";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";
import type { AppCommand, AppEvent } from "../shared/protocol";
import { createGate } from "./gate";
import { createHub } from "./hub";
import { serve } from "./node";

// The process the app starts while Settings → Remote access is on. Commands arrive on stdin and events leave on
// stdout, one JSON object per line, as with the workers. Closing stdin stops the server.

/** Whether Node was started on this file, and not on a test or the dev server that imports it. */
export function startedAs(moduleURL: string) {
  try {
    return process.argv[1] !== undefined && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(moduleURL));
  } catch {
    return false;
  }
}

export function startHost(moduleURL: string, app: (request: Request) => Promise<Response> | Response) {
  const write = process.stdout.write.bind(process.stdout);
  // Whatever else prints must not pass for an event.
  process.stdout.write = process.stderr.write.bind(process.stderr) as typeof process.stdout.write;
  const emit = (event: AppEvent) => void write(JSON.stringify(event) + "\n");

  const hub = createHub({ emit });
  // The build puts the page's files beside the server's: dist/server/server.js and dist/client.
  const respond = createGate({ hub, app, clientDir: join(dirname(fileURLToPath(moduleURL)), "../client") });
  let server: Server | undefined;

  function listen(port: number) {
    let listening = false;
    const started = serve(respond);
    server = started;
    started.on("error", (error: NodeJS.ErrnoException) => {
      if (listening) return;
      emit({ type: "failed", code: error.code === "EADDRINUSE" ? "portInUse" : "error", message: error.message });
    });
    started.listen(port, "127.0.0.1", () => {
      listening = true;
      const { port: taken } = started.address() as AddressInfo;
      hub.addLocalPort(taken);
      emit({ type: "listening", port: taken });
    });
  }

  const input = createInterface({ input: process.stdin, crlfDelay: Infinity });
  input.on("line", (line) => {
    let command: AppCommand;
    try {
      command = JSON.parse(line) as AppCommand;
    } catch {
      return;
    }
    try {
      hub.handle(command);
      if (command?.type === "configure" && !server) listen(Number(command.port) || 0);
    } catch (error) {
      // One command the server could not take does not end it for the devices.
      process.stderr.write(`${error instanceof Error ? error.stack : String(error)}\n`);
    }
  });
  input.on("close", () => {
    hub.close();
    server?.closeAllConnections();
    server?.close();
    process.exit(0);
  });
}

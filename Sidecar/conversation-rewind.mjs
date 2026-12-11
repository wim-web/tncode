import { mkdirSync, rmSync } from "node:fs";
import { join } from "node:path";

const uuid = /^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/i;

/** The visible boundary the app offers for editing a sent message. */
export function rewindBoundary(history, messageID) {
  const index = history.findIndex(({ id }) => id === messageID);
  const message = history[index];
  if (message?.role !== "user" || message.idleCompaction) return;
  const previous = history[index - 1];
  if (index === 0 || (previous.role === "assistant" && previous.canFork === true &&
      !previous.incompleteReply && !previous.isProgress && !previous.widget)) return index;
}

/** The app installs the staged files only after closing the worker that owns the live history. */
export function prepareRewind(request, { emit, threadID, sessionDir, idle, prepare }) {
  const { requestID, threadID: requestedThread, messageID } = request;
  if (typeof requestID !== "string" || !uuid.test(requestID)) return;
  const finish = (error) => emit({ type: "rewindPrepared", requestID, error });
  if (!idle) return finish("Wait for the conversation to be ready before editing a sent message.");
  if (requestedThread !== threadID || typeof messageID !== "string" || !messageID) {
    return finish("The message’s conversation is no longer open.");
  }

  const destination = join(sessionDir, ".rewind-" + requestID);
  try {
    // Prepare and validate the contents before creating the staging folder. An existing request owns its folder.
    const write = prepare(messageID);
    if (!write) return finish("Choose a sent message at the start of a turn.");
    mkdirSync(destination, { mode: 0o700 });
    try {
      write(destination);
    } catch (error) {
      rmSync(destination, { recursive: true, force: true });
      throw error;
    }
    finish();
  } catch {
    finish("Could not prepare the conversation history. Try again.");
  }
}

/** The saved native session may still contain the discarded turns. */
export function rewoundRecord({ session, cursor, ...record }) {
  return record.role === "assistant" ? { ...record, rewound: true } : record;
}

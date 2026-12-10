import { createAssistantStreaming, defaultResponseStreamingMode, responseStreamingMode } from "./assistant-streaming.mjs";

// A tool call or a question follows the text written before it, which then shows whole.
const completesReply = new Set(["activity", "toolApproval", "agentQuestion"]);

// Each partial contains the whole reply so far. The app shows it as T3 Code's response streaming does
// (assistant-streaming.mjs), in the mode the turn started with.
// `keepsReplyAcrossHistory`: the reply joins the history only when the turn ends (agent-worker), so a history sent
// during the turn, which clears the app's streaming reply, is followed by the reply shown before it.
export function createWorkerOutput(write, { keepsReplyAcrossHistory = false, now = () => performance.now() } = {}) {
  let mode = defaultResponseStreamingMode;
  let streaming = createAssistantStreaming(mode);
  let idleTimer;

  function send(event) {
    write(JSON.stringify(event) + "\n");
  }

  function sendPartial(text) {
    if (text !== undefined) send({ type: "partial", text });
  }

  function armIdleFlush() {
    if (idleTimer) return;
    const due = streaming.nextIdleFlushAt();
    if (due === null) return;
    idleTimer = setTimeout(() => {
      idleTimer = undefined;
      if (!write) return;
      sendPartial(streaming.takeIdleFlush(now()));
      armIdleFlush();
    }, Math.max(0, due - now()));
  }

  function reset() {
    clearTimeout(idleTimer);
    idleTimer = undefined;
    streaming.reset();
  }

  return {
    resetReply: reset,
    emit(event) {
      if (!write) return;
      if (event.type === "partial" && event.text) {
        sendPartial(streaming.filter(event.text, now()));
        armIdleFlush();
        return;
      }
      if (completesReply.has(event.type)) sendPartial(streaming.complete(now()));
      // History and the end of the turn carry the reply itself; an empty partial clears it.
      const shown = streaming.delivered;
      const endsReply = event.type === "partial" || event.type === "finished" || event.type === "ready" ||
        event.type === "fatal" || (event.type === "history" && !keepsReplyAcrossHistory);
      if (endsReply) reset();
      send(event);
      if (event.type === "history" && keepsReplyAcrossHistory && shown) sendPartial(shown);
    },
    /** Each prompt brings the mode, as T3 Code reads it when a run starts. */
    setResponseStreaming(value) {
      const next = responseStreamingMode(value);
      if (next === mode) return;
      mode = next;
      reset();
      streaming = createAssistantStreaming(mode);
    },
    close() {
      reset();
      write = undefined;
    },
  };
}

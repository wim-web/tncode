// A stand-in for the Claude Agent SDK in claude-agent.test.mjs. Each query() records its options and the user messages
// it reads; the test's `onPrompt` answers them with SDK messages through `emit`.
export function fakeClaudeSdk({ init = {}, settings = {}, usage, onPrompt } = {}) {
  const queries = [];

  function query({ prompt, options }) {
    const outbox = [];
    let wake;
    let ended = false;
    const record = {
      options,
      prompts: [],
      mcp: undefined,
      interrupts: 0,
      stoppedTasks: [],
      closed: false,
      emit(...messages) {
        outbox.push(...messages);
        wake?.();
      },
      fail(error) {
        outbox.push(error);
        wake?.();
      },
      end() {
        ended = true;
        wake?.();
      },
    };
    queries.push(record);
    const promptRead = new Set();
    record.nextPrompt = () => new Promise((resolve) => promptRead.add(resolve));
    void (async () => {
      for await (const message of prompt) {
        record.prompts.push(message);
        for (const resolve of promptRead) resolve(message);
        promptRead.clear();
        await onPrompt?.(record, message);
      }
    })();
    const messages = (async function* () {
      while (true) {
        if (outbox.length) {
          const next = outbox.shift();
          if (next instanceof Error) throw next;
          yield next;
          continue;
        }
        if (ended) return;
        await new Promise((resolve) => { wake = resolve; });
        wake = undefined;
      }
    })();
    return Object.assign(messages, {
      initializationResult: async () => (typeof init === "function" ? init(record) : init),
      usage_EXPERIMENTAL_MAY_CHANGE_DO_NOT_RELY_ON_THIS_API_YET: async (options) => {
        record.usageOptions = options;
        return typeof usage === "function" ? usage() : usage;
      },
      setMcpServers: async (servers) => {
        record.mcp = servers;
        return { added: Object.keys(servers), removed: [], errors: {} };
      },
      interrupt: async () => { record.interrupts += 1; },
      stopTask: async (taskId) => { record.stoppedTasks.push(taskId); },
      close: () => {
        record.closed = true;
        record.end();
      },
    });
  }

  return { query, queries, resolveSettings: async () => ({ effective: settings }) };
}

export async function status({ runtime, cwd }) {
  const claude = await import("../claude-agent.mjs");
  const sdk = fakeClaudeSdk({ init: JSON.parse(runtime.env.CLAUDE_FIXTURE_INIT) });
  return claude.status({ runtime, cwd }, {
    query: sdk.query,
    findAgent: () => ({ path: runtime.binaryPath, folders: [] }),
    programVersion: () => runtime.env.CLAUDE_FIXTURE_VERSION,
  });
}

let messageNumber = 0;

/** A streamed assistant reply to the prompt `uuid`, split into deltas, then its full message. */
export function reply(uuid, text, { parent = null } = {}) {
  const id = `msg_${++messageNumber}`;
  const echo = { parent_tool_use_id: parent, user_message_uuid: uuid };
  const half = Math.ceil(text.length / 2);
  const delta = (part) => ({ type: "content_block_delta", index: 0, delta: { type: "text_delta", text: part } });
  return [
    { type: "stream_event", event: { type: "message_start", message: { id } }, ...echo },
    { type: "stream_event", event: { type: "content_block_start", index: 0, content_block: { type: "text", text: "" } }, ...echo },
    { type: "stream_event", event: delta(text.slice(0, half)), ...echo },
    { type: "stream_event", event: delta(text.slice(half)), ...echo },
    { type: "assistant", message: { id, content: [{ type: "text", text }] }, ...echo },
  ];
}

/** Claude calling tools, as the assistant message that carries the tool_use blocks. */
export function toolUse(uuid, ...calls) {
  return {
    type: "assistant",
    message: {
      id: `msg_${++messageNumber}`,
      content: calls.map(([name, input], index) => ({ type: "tool_use", id: `tool_${index}`, name, input })),
    },
    parent_tool_use_id: null,
    user_message_uuid: uuid,
  };
}

/** The result that ends the native turn answering `uuids`. */
export function result(uuids, extra = {}) {
  return {
    type: "result", subtype: "success", is_error: false, result: "", num_turns: 1,
    user_message_uuids: [uuids].flat(), ...extra,
  };
}

import type { AccountLimits, Message, ThreadList, ThreadState, ThreadUpdate } from "../shared/protocol";

// The page's copy of what the Mac shows: the thread list, and the conversation of the thread on screen. One event
// stream keeps both current; the server sends what changed.

export interface ThreadView {
  id: string;
  /** False until the first update arrived. */
  loaded: boolean;
  messages: Message[];
  /** The reply being written. */
  partial: string;
  state: ThreadState;
}

export interface LiveState {
  list: ThreadList | null;
  /** The accounts the Mac sidebar shows limits for; null until the Mac said. */
  limits: AccountLimits[] | null;
  thread: ThreadView | null;
  /** False while the stream is being reopened. */
  online: boolean;
}

export const emptyLive: LiveState = { list: null, limits: null, thread: null, online: true };

export function emptyThread(id: string): ThreadView {
  return { id, loaded: false, messages: [], partial: "", state: { phase: "ready" } };
}

/** The thread with an update applied. Messages before `from` stay the same objects, so their rows are not redrawn. */
export function applyThread(view: ThreadView, update: ThreadUpdate): ThreadView {
  const { from = 0, messages = [], partialFrom = 0, partial = "", ...state } = update;
  return {
    id: view.id,
    loaded: true,
    messages: from >= view.messages.length && messages.length === 0 ? view.messages : [...view.messages.slice(0, from), ...messages],
    partial: view.partial.slice(0, partialFrom) + partial,
    state,
  };
}

/** A stream this quiet is taken for dead: the server pings every 15 seconds. */
const quietLimitMs = 40_000;
const retryRefusedMs = 5_000;

export class Live {
  private state: LiveState = emptyLive;
  private listeners = new Set<() => void>();
  private source: EventSource | null = null;
  /** The thread the page shows, null for the list, undefined while no page listens. */
  private wanted: string | null | undefined;
  private lastEvent = 0;
  private watchdog: ReturnType<typeof setInterval> | null = null;
  private retry: ReturnType<typeof setTimeout> | null = null;
  /** The server closed the stream for good: the device may have been disconnected. */
  onRefused: (() => void) | null = null;

  subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  };

  snapshot = () => this.state;

  private set(change: Partial<LiveState>) {
    this.state = { ...this.state, ...change };
    for (const listener of this.listeners) listener();
  }

  /** Shows the list (`null`) or one thread, opening the stream for it. */
  connect(threadID: string | null) {
    const id = threadID?.toUpperCase() ?? null;
    if (this.state.thread?.id !== id) this.set({ thread: id ? emptyThread(id) : null });
    if (this.wanted === id && this.source && this.source.readyState !== EventSource.CLOSED) return;
    this.wanted = id;
    this.open();
    if (!this.watchdog) {
      this.watchdog = setInterval(() => this.check(), 10_000);
      document.addEventListener("visibilitychange", this.check);
    }
  }

  disconnect() {
    this.wanted = undefined;
    this.close();
    if (this.watchdog) clearInterval(this.watchdog);
    this.watchdog = null;
    document.removeEventListener("visibilitychange", this.check);
    this.state = emptyLive;
  }

  private close() {
    if (this.retry) clearTimeout(this.retry);
    this.retry = null;
    this.source?.close();
    this.source = null;
  }

  private open() {
    this.close();
    if (this.wanted === undefined) return;
    const source = new EventSource(this.wanted ? `/api/events?thread=${this.wanted}` : "/api/events");
    this.source = source;
    this.lastEvent = Date.now();
    const heard = () => {
      this.lastEvent = Date.now();
      if (!this.state.online) this.set({ online: true });
    };
    source.onopen = heard;
    source.addEventListener("ping", heard);
    source.addEventListener("threads", (event) => {
      heard();
      this.set({ list: JSON.parse((event as MessageEvent<string>).data) as ThreadList });
    });
    source.addEventListener("limits", (event) => {
      heard();
      this.set({ limits: JSON.parse((event as MessageEvent<string>).data) as AccountLimits[] });
    });
    source.addEventListener("thread", (event) => {
      heard();
      const view = this.state.thread;
      if (view) this.set({ thread: applyThread(view, JSON.parse((event as MessageEvent<string>).data) as ThreadUpdate) });
    });
    source.addEventListener("gone", () => this.refused());
    source.onerror = () => {
      if (this.source !== source) return;
      // The browser reopens a stream that dropped; one the server refused stays closed.
      if (source.readyState === EventSource.CLOSED) this.refused();
      else if (this.state.online) this.set({ online: false });
    };
  }

  private refused() {
    this.close();
    if (this.state.online) this.set({ online: false });
    this.onRefused?.();
    this.retry = setTimeout(() => this.open(), retryRefusedMs);
  }

  private check = () => {
    if (this.wanted === undefined || document.visibilityState !== "visible") return;
    if (!this.source || this.source.readyState === EventSource.CLOSED || Date.now() - this.lastEvent > quietLimitMs) {
      if (this.state.online) this.set({ online: false });
      this.open();
    }
  };
}

export const live = new Live();

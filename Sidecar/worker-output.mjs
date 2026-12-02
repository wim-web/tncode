// Each partial contains the whole reply so far.
export function createWorkerOutput(write) {
  let nextPartialAt = 0;
  let pending;
  let timer;

  function send(event) {
    write(JSON.stringify(event) + "\n");
  }

  function flushPartial() {
    clearTimeout(timer);
    timer = undefined;
    send(pending);
    pending = undefined;
    nextPartialAt = performance.now() + 50;
  }

  return {
    emit(event) {
      if (!write) return;
      if (event.type === "partial" && event.text) {
        pending = event;
        const remaining = nextPartialAt - performance.now();
        if (remaining <= 0) flushPartial();
        else timer ??= setTimeout(flushPartial, remaining);
      } else {
        if (pending) flushPartial();
        nextPartialAt = 0;
        send(event);
      }
    },
    close() {
      clearTimeout(timer);
      pending = undefined;
      write = undefined;
    },
  };
}

const noop = () => {};
const cancelled = Object.freeze({ ok: false, error: "cancelled" });

async function execute(tool, input, signal) {
  if (signal.aborted) return cancelled;
  let abort;
  const cancellation = new Promise((resolve) => {
    abort = () => resolve(cancelled);
    signal.addEventListener("abort", abort, { once: true });
  });
  try {
    const result = await Promise.race([
      tool.execute(input, signal),
      cancellation,
    ]);
    return signal.aborted ? cancelled : result;
  } catch {
    return signal.aborted ? cancelled : { ok: false, error: "failed" };
  } finally {
    signal.removeEventListener("abort", abort);
  }
}

/** @type {typeof import("./index").createRegistry} */
export function createRegistry(host) {
  const names = new Map();

  function owner(parent, parentDisposed = false) {
    let disposed = parentDisposed;
    const cleanups = new Set();
    function dispose() {
      if (disposed) return;
      disposed = true;
      parent?.delete(dispose);
      for (const cleanup of cleanups) cleanup();
    }
    if (!disposed) parent?.add(dispose);
    return {
      dispose,
      child: () => owner(cleanups, disposed),
      async add(tool) {
        if (!host || disposed) return noop;
        const { name } = tool;
        if (names.has(name)) {
          console.warn("Duplicate WebMCP registration");
          return noop;
        }
        const controller = new AbortController();
        names.set(name, controller);
        function release() {
          if (names.get(name) !== controller) return;
          names.delete(name);
          cleanups.delete(release);
          controller.abort();
        }
        cleanups.add(release);
        try {
          await host.register(
            {
              ...tool,
              execute: (input, signal) =>
                execute(
                  tool,
                  input,
                  AbortSignal.any([controller.signal, signal]),
                ),
            },
            controller.signal,
          );
          return release;
        } catch {
          if (!controller.signal.aborted) {
            release();
            console.warn("WebMCP registration failed");
          }
          return noop;
        }
      },
    };
  }
  return owner();
}

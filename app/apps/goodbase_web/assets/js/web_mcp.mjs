const unavailable = { ok: false, error: "unavailable" };
const cancelled = { ok: false, error: "cancelled" };

async function request(hook, event, input, signal) {
  if (signal.aborted) return cancelled;
  let timer, onAbort;
  const interrupted = new Promise((resolve) => {
    onAbort = () => resolve(cancelled);
    signal.addEventListener("abort", onAbort);
    timer = setTimeout(() => resolve(unavailable), 10000);
  });
  try {
    const reply = await Promise.race([hook.pushEvent(event, input), interrupted]);
    return signal.aborted ? cancelled : reply ?? unavailable;
  } catch {
    return signal.aborted ? cancelled : unavailable;
  } finally {
    clearTimeout(timer);
    signal.removeEventListener("abort", onAbort);
  }
}

export function createWebMCPHook(registry, hostAvailable) {
  function dispose(hook) {
    const scope = hook.webMCPScope;
    if (!scope) return;
    hook.webMCPScope = null;
    scope.controller.abort();
    scope.owner.dispose();
  }

  async function discover(hook) {
    if (!hostAvailable) return;
    const key = hook.el.dataset.webmcpKey;
    if (key === hook.webMCPScope?.key) return;
    dispose(hook);
    if (!key) return;

    const owner = registry.child();
    const controller = new AbortController();
    hook.webMCPScope = { key, owner, controller };
    const { signal } = controller;
    const { tools } = await request(hook, "webmcp:list", {}, signal);
    if (signal.aborted || !Array.isArray(tools)) return;

    for (const descriptor of tools) {
      owner.add({
        ...descriptor,
        execute(args, caller) {
          const input = { name: descriptor.name, args };
          return request(hook, "webmcp:call", input, AbortSignal.any([signal, caller]));
        },
      }).catch(() => console.warn("WebMCP registration failed"));
    }
  }

  return {
    mounted() {
      return discover(this);
    },
    updated() {
      if (!this.webMCPDisconnected) return discover(this);
    },
    disconnected() {
      this.webMCPDisconnected = true;
      dispose(this);
    },
    reconnected() {
      this.webMCPDisconnected = false;
      return discover(this);
    },
    destroyed() {
      dispose(this);
    },
  };
}

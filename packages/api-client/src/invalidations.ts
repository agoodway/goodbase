import type { Channel } from "phoenix";
import type { GoodBaseSocket } from "./socket";

export interface InvalidationTarget {
  accountId: string;
  accountSlug: string;
  resource: string;
}
export type InvalidationStatus =
  | "idle"
  | "joining"
  | "live"
  | "recovering"
  | "denied"
  | "incompatible";
export interface InvalidationListener {
  onStatus?: (status: InvalidationStatus, error?: unknown) => void;
  onInvalidate: () => void;
  onDenied?: () => void;
}

type Socket = Pick<GoodBaseSocket, "channel" | "onStatusChange" | "getStatus">;
const pools = new WeakMap<Socket, Map<string, Subscription>>();
function valid(frame: unknown) {
  return (
    !!frame &&
    typeof frame === "object" &&
    "v" in frame &&
    frame.v === 1 &&
    Object.keys(frame).length === 1
  );
}

class Subscription {
  listeners = new Set<InvalidationListener>();
  status: InvalidationStatus = "idle";
  error?: unknown;
  private channel?: Channel;
  private timer?: ReturnType<typeof setTimeout>;
  private attempts = 0;
  private off?: () => void;
  constructor(
    private socket: Socket,
    private topic: string,
    readonly id: string,
    private forget: () => void,
  ) {}
  private notify(status: InvalidationStatus, error?: unknown) {
    this.status = status;
    this.error = error;
    for (const l of this.listeners) l.onStatus?.(status, error);
  }
  private refresh() {
    for (const l of this.listeners) l.onInvalidate();
  }
  private clear() {
    const old = this.channel;
    this.channel = undefined;
    clearTimeout(this.timer);
    old?.leave();
  }
  stop() {
    this.forget();
    this.off?.();
    this.clear();
  }
  private terminal(status: "denied" | "incompatible", error: unknown) {
    this.stop();
    this.notify(status, error);
    if (status === "denied") for (const l of this.listeners) l.onDenied?.();
  }
  start() {
    this.off = this.socket.onStatusChange((s) => {
      if (s === "auth_error") this.terminal("denied", s);
      else if (s === "closed") {
        this.stop();
        this.notify("idle");
      } else if (s === "connecting" || s === "error") this.notify("recovering");
    });
    if (this.socket.getStatus() === "auth_error")
      return this.terminal("denied", "auth_error");
    this.notify("joining");
    this.join();
  }
  private restart(error: unknown, minimum = 0) {
    this.clear();
    this.notify("recovering", error);
    const delay = Math.min(30000, 500 * 2 ** this.attempts++);
    this.timer = setTimeout(
      () => this.join(),
      minimum + delay * (0.5 + Math.random() / 2),
    );
  }
  private join() {
    if (!this.listeners.size) return;
    const ch = this.socket.channel(this.topic, { v: 1, account_id: this.id });
    this.channel = ch;
    const current = (fn: (data: unknown) => void) => (data: unknown) => {
      if (this.channel === ch) fn(data);
    };
    const accept = (frame: unknown) => {
      if (frame && typeof frame === "object" && "v" in frame && frame.v !== 1) {
        this.terminal("incompatible", "unsupported_version");
        return;
      }
      if (!valid(frame)) {
        this.notify("recovering", "malformed_frame");
        this.refresh();
        return;
      }
      this.attempts = 0;
      this.notify("live");
      this.refresh();
    };
    ch.on("invalidate", current(accept));
    ch.on(
      "access_revoked",
      current((frame) =>
        this.terminal(
          "denied",
          valid(frame) ? "access_revoked" : "malformed_frame",
        ),
      ),
    );
    ch.onClose(() => {
      if (this.channel === ch) this.restart("closed");
    });
    ch.onError(current((e) => this.notify("recovering", e)));
    ch.join()
      .receive("ok", current(accept))
      .receive(
        "timeout",
        current(() => this.notify("recovering", "timeout")),
      )
      .receive(
        "error",
        current((e) => {
          const reason = (e as { reason?: string } | null)?.reason;
          if (reason === "unsupported_version")
            this.terminal("incompatible", reason);
          else if (reason === "not_found" || reason === "insufficient_scope")
            this.terminal("denied", reason);
          else if (reason === "throttled") this.restart(reason, 60000);
          else this.notify("recovering", e);
        }),
      );
  }
}

export function subscribeInvalidations(
  socket: Socket,
  target: InvalidationTarget,
  listener: InvalidationListener,
) {
  const { accountId, accountSlug, resource } = target;
  if (
    typeof accountId !== "string" ||
    !accountId ||
    typeof accountSlug !== "string" ||
    typeof resource !== "string" ||
    !/^[a-z0-9]+(-[a-z0-9]+)*$/.test(accountSlug) ||
    !/^[a-z][a-z0-9_]{0,62}$/.test(resource)
  )
    throw new Error("Invalid realtime target");
  const topic = `app:changes:${accountSlug}:${resource}`;
  const pool = pools.get(socket) ?? new Map<string, Subscription>();
  pools.set(socket, pool);
  const existing = pool.get(topic);
  if (existing && existing.id !== accountId)
    throw new Error("Conflicting account binding");
  const entry: Subscription =
    existing ??
    new Subscription(socket, topic, accountId, () => {
      if (pool.get(topic) === entry) pool.delete(topic);
    });
  pool.set(topic, entry);
  const item = { ...listener };
  entry.listeners.add(item);
  if (!existing) entry.start();
  else {
    item.onStatus?.(entry.status, entry.error);
    if (entry.status === "live") item.onInvalidate();
  }
  return () => {
    if (entry.listeners.delete(item) && !entry.listeners.size) entry.stop();
  };
}

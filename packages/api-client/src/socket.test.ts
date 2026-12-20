import { describe, expect, test } from "bun:test";
import type { Channel } from "phoenix";
import { createGoodBaseClient } from "./client";
import {
  type PhoenixSocketLike,
  type SocketFactory,
  type SocketStatus,
  createGoodBaseSocket,
  toWebSocketUrl,
} from "./socket";

class FakePhoenixSocket implements PhoenixSocketLike {
  readonly endPoint: string;
  readonly paramsFn: () => Record<string, unknown>;
  connectCount = 0;
  disconnectCount = 0;
  connectTokens: Array<unknown> = [];
  joinedTopics: string[] = [];
  private connected = false;

  private openCallbacks: Array<() => void> = [];
  private closeCallbacks: Array<(event: unknown) => void> = [];
  private errorCallbacks: Array<(event: unknown) => void> = [];
  private connectWaiters: Array<{ target: number; resolve: () => void }> = [];

  constructor(endPoint: string, paramsFn: () => Record<string, unknown>) {
    this.endPoint = endPoint;
    this.paramsFn = paramsFn;
  }

  connect(): void {
    this.connectCount += 1;
    this.connectTokens.push(this.paramsFn().token);
    const remaining: typeof this.connectWaiters = [];
    for (const waiter of this.connectWaiters) {
      if (this.connectCount >= waiter.target) {
        waiter.resolve();
      } else {
        remaining.push(waiter);
      }
    }
    this.connectWaiters = remaining;
  }

  waitForConnect(count: number): Promise<void> {
    if (this.connectCount >= count) {
      return Promise.resolve();
    }
    return new Promise((resolve) => {
      this.connectWaiters.push({ target: count, resolve });
    });
  }

  isConnected(): boolean {
    return this.connected;
  }

  disconnect(): void {
    this.connected = false;
    this.disconnectCount += 1;
  }

  channel(topic: string): Channel {
    this.joinedTopics.push(topic);
    return { topic } as unknown as Channel;
  }

  onOpen(cb: () => void): string {
    this.openCallbacks.push(cb);
    return "open";
  }

  onClose(cb: (event: unknown) => void): string {
    this.closeCallbacks.push(cb);
    return "close";
  }

  onError(cb: (event: unknown) => void): string {
    this.errorCallbacks.push(cb);
    return "error";
  }

  emitOpen(): void {
    this.connected = true;
    for (const cb of this.openCallbacks) cb();
  }

  emitClose(): void {
    this.connected = false;
    for (const cb of this.closeCallbacks) cb({});
  }

  emitError(): void {
    for (const cb of this.errorCallbacks) cb(new Error("boom"));
  }
}

function makeFakeFactory(holder: {
  fake: FakePhoenixSocket | null;
}): SocketFactory {
  return (endPoint, opts) => {
    const params = opts?.params;
    const paramsFn: () => Record<string, unknown> =
      typeof params === "function"
        ? () => (params as () => Record<string, unknown>)()
        : () => (params ?? {}) as Record<string, unknown>;
    const instance = new FakePhoenixSocket(endPoint, paramsFn);
    holder.fake = instance;
    return instance;
  };
}

describe("GoodBaseSocket", () => {
  test("toWebSocketUrl converts http/https baseUrl to ws/wss /api/v1/socket", () => {
    expect(toWebSocketUrl("http://localhost:4000")).toBe(
      "ws://localhost:4000/api/v1/socket",
    );
    expect(toWebSocketUrl("https://app.example.com/")).toBe(
      "wss://app.example.com/api/v1/socket",
    );
  });

  test("mints a fresh token on initial connect and again on unexpected disconnect", async () => {
    const holder: { fake: FakePhoenixSocket | null } = { fake: null };
    let tokenCounter = 0;
    const statuses: SocketStatus[] = [];

    const socket = createGoodBaseSocket({
      baseUrl: "http://localhost:4000",
      fetchSocketToken: async () => {
        tokenCounter += 1;
        return `sock_tok_${tokenCounter}`;
      },
      reconnectAfterMs: () => 5,
      socketFactory: makeFakeFactory(holder),
    });

    socket.onStatusChange((status) => statuses.push(status));
    socket.channel("notifications:acme");

    await socket.connect();
    const fake = holder.fake;
    expect(fake).not.toBeNull();
    if (!fake) {
      throw new Error("Expected fake socket to be initialized");
    }

    expect(fake.endPoint).toBe("ws://localhost:4000/api/v1/socket");
    expect(fake.connectTokens).toEqual(["sock_tok_1"]);
    expect(fake.joinedTopics).toEqual(["notifications:acme"]);

    fake.emitOpen();
    expect(socket.getStatus()).toBe("open");

    const reconnectDone = fake.waitForConnect(2);
    fake.emitClose();
    await reconnectDone;

    expect(fake.connectTokens).toEqual(["sock_tok_1", "sock_tok_2"]);

    socket.disconnect();
    expect(socket.getStatus()).toBe("closed");
    await Promise.resolve();
    expect(fake.connectTokens).toEqual(["sock_tok_1", "sock_tok_2"]);
    expect(statuses).toContain("connecting");
    expect(statuses).toContain("open");
    expect(statuses[statuses.length - 1]).toBe("closed");
  });

  test("connect() is a no-op while already open", async () => {
    const holder: { fake: FakePhoenixSocket | null } = { fake: null };
    let tokenCalls = 0;

    const socket = createGoodBaseSocket({
      baseUrl: "http://localhost:4000",
      fetchSocketToken: async () => {
        tokenCalls += 1;
        return `sock_tok_${tokenCalls}`;
      },
      socketFactory: makeFakeFactory(holder),
    });

    await socket.connect();
    holder.fake?.emitOpen();
    expect(socket.getStatus()).toBe("open");

    await socket.connect();
    expect(socket.getStatus()).toBe("open");
    expect(tokenCalls).toBe(1);
    expect(holder.fake?.connectCount).toBe(1);
  });

  test("disconnect() during pending fetchSocketToken prevents connecting", async () => {
    const holder: { fake: FakePhoenixSocket | null } = { fake: null };
    const deferred: { resolve: ((token: string) => void) | null } = {
      resolve: null,
    };

    const socket = createGoodBaseSocket({
      baseUrl: "http://localhost:4000",
      fetchSocketToken: () =>
        new Promise<string>((resolve) => {
          deferred.resolve = resolve;
        }),
      socketFactory: makeFakeFactory(holder),
    });

    const connectPromise = socket.connect();
    expect(socket.getStatus()).toBe("connecting");

    socket.disconnect();
    expect(socket.getStatus()).toBe("closed");

    deferred.resolve?.("late_token");
    await connectPromise;

    expect(socket.getStatus()).toBe("closed");
    expect(holder.fake?.connectCount).toBe(0);
  });

  test("rejecting fetchSocketToken calls onTokenError, transitions to error, and retries", async () => {
    const holder: { fake: FakePhoenixSocket | null } = { fake: null };
    const tokenErrors: unknown[] = [];
    let attempt = 0;

    const socket = createGoodBaseSocket({
      baseUrl: "http://localhost:4000",
      fetchSocketToken: async () => {
        attempt += 1;
        if (attempt === 1) {
          throw new Error("token endpoint down");
        }
        return "recovered_token";
      },
      reconnectAfterMs: () => 5,
      onTokenError: (err) => tokenErrors.push(err),
      socketFactory: makeFakeFactory(holder),
    });

    const fake = holder.fake;
    expect(fake).not.toBeNull();
    if (!fake) {
      throw new Error("Expected fake socket to be initialized");
    }

    const recovered = fake.waitForConnect(1);
    await socket.connect();
    expect(tokenErrors).toHaveLength(1);
    expect(socket.getStatus()).toBe("error");

    await recovered;
    fake.emitOpen();
    expect(socket.getStatus()).toBe("open");
    expect(fake.connectTokens).toEqual(["recovered_token"]);

    socket.disconnect();
  });
});

test("forbidden token mint pauses without refreshing valid credentials", async () => {
  const holder = { fake: null as FakePhoenixSocket | null };
  let attempts = 0;
  let refreshes = 0;
  const errors: unknown[] = [];
  const socket = createGoodBaseSocket({
    baseUrl: "https://example.org",
    socketPath: "/custom",
    params: { tenant: "acme" },
    socketFactory: makeFakeFactory(holder),
    reconnectAfterMs: () => 1,
    fetchSocketToken: async () => {
      attempts++;
      throw { status: 403 };
    },
    refreshAccessToken: async () => {
      refreshes++;
      return "next";
    },
    onAuthError: (reason) => errors.push(reason),
  });
  await socket.connect(() => true);
  await Bun.sleep(10);
  expect(socket.getStatus()).toBe("auth_error");
  socket.disconnect();
  expect(attempts).toBe(1);
  expect(refreshes).toBe(0);
  expect(errors).toEqual([{ status: 403 }]);
  expect(holder.fake?.endPoint).toBe("wss://example.org/custom");
  expect(holder.fake?.paramsFn().tenant).toBe("acme");
});

test("a 401 body arriving after refresh recovery reconnects instead of expiring the session", async () => {
  const holder = { fake: null as FakePhoenixSocket | null };
  const reading = Promise.withResolvers<void>();
  const body = Promise.withResolvers<string>();
  let recovered = false;
  const client = createGoodBaseClient({
    baseUrl: "https://example.org",
    getAccessToken: () => (recovered ? "new" : "old"),
    refreshAccessToken: async () => {
      throw new TypeError("offline");
    },
    fetch: (async (request: Request) => {
      if (request.headers.get("Authorization") === "Bearer new")
        return Response.json({ data: { token: "fresh" } });
      const response = new Response(null, { status: 401 });
      response.text = () => {
        reading.resolve();
        return body.promise;
      };
      return response;
    }) as typeof fetch,
  });
  const socket = createGoodBaseSocket({
    client,
    socketFactory: makeFakeFactory(holder),
    reconnectAfterMs: () => 1,
  });
  const pending = socket.connect(() => !recovered);
  await reading.promise;
  recovered = true;
  body.resolve("Unauthorized");
  await pending;
  expect(socket.getStatus()).toBe("error");
  await holder.fake?.waitForConnect(1);
  expect(holder.fake?.connectTokens).toEqual(["fresh"]);
  socket.disconnect();
});

for (const failure of ["retryable", "rejected"]) {
  test(`401 with ${failure} refresh pauses until explicit reconnect`, async () => {
    const holder = { fake: null as FakePhoenixSocket | null };
    let attempts = 0;
    let refreshes = 0;
    let errors = 0;
    const socket = createGoodBaseSocket({
      baseUrl: "https://example.org",
      socketFactory: makeFakeFactory(holder),
      reconnectAfterMs: () => 1,
      fetchSocketToken: async () => {
        if (++attempts === 1) throw { status: 401 };
        return "new";
      },
      refreshAccessToken: async () => {
        refreshes++;
        if (failure === "retryable") throw new TypeError("offline");
        return null;
      },
      onAuthError: () => errors++,
    });
    await socket.connect(() => failure === "retryable");
    holder.fake?.emitClose();
    await Bun.sleep(10);
    expect(socket.getStatus()).toBe(
      failure === "retryable" ? "error" : "auth_error",
    );
    expect(attempts).toBe(1);
    expect(refreshes).toBe(1);
    expect(errors).toBe(failure === "retryable" ? 0 : 1);
    await socket.connect();
    expect(holder.fake?.connectTokens).toEqual(["new"]);
    socket.disconnect();
  });
}

test("unauthorized join after a successful reconnect pauses the socket", async () => {
  const fake = new FakePhoenixSocket("wss://example.org", () => ({}));
  const joinEvents = new Map<string, (reason: unknown) => void>();
  const push = {
    receive: (event: string, cb: (reason: unknown) => void) => {
      joinEvents.set(event, cb);
      return push;
    },
  };
  fake.channel = () => ({ join: () => push }) as unknown as Channel;
  let refreshes = 0;
  let errors = 0;
  const socket = createGoodBaseSocket({
    baseUrl: "https://example.org",
    socketFactory: () => fake,
    fetchSocketToken: async () => "token",
    refreshAccessToken: async () => {
      refreshes++;
      return "new";
    },
    onAuthError: () => errors++,
  });
  await socket.connect();
  fake.emitOpen();
  const rejected: boolean[] = [];
  socket.onStatusChange((status, expired) => {
    if (status === "auth_error") rejected.push(Boolean(expired));
  });
  socket.channel("topic").join();
  joinEvents.get("error")?.({ reason: "unauthorized" });
  await fake.waitForConnect(2);
  fake.emitOpen();
  joinEvents.get("error")?.({ reason: "unauthorized" });
  expect(refreshes).toBe(0);
  expect(rejected).toEqual([false]);
  expect(errors).toBe(1);
  expect(socket.getStatus()).toBe("auth_error");
  socket.disconnect();
});

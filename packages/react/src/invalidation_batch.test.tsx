import { expect, test } from "bun:test";
import {
  AuthStore,
  type PhoenixSocketLike,
  createGoodBaseSocket,
} from "@agoodway/goodbase-api-client";
import {
  QueryClient,
  QueryClientProvider,
  QueryObserver,
} from "@tanstack/react-query";
import { Window } from "happy-dom";
import type { Channel } from "phoenix";
import { act } from "react";
import { createRoot } from "react-dom/client";
import {
  AuthProvider,
  RealtimeProvider,
  useRealtimeInvalidation,
} from "./index";

class FakeChannel {
  private handlers = new Map<string, Array<(payload: unknown) => void>>();
  private joinCallbacks = new Map<string, (payload: unknown) => void>();

  on(event: string, cb: (payload: unknown) => void): number {
    const list = this.handlers.get(event) ?? [];
    list.push(cb);
    this.handlers.set(event, list);
    return list.length;
  }

  onError(cb: (data: unknown) => void) {
    return this.on("error", cb);
  }

  onClose(cb: (data: unknown) => void) {
    return this.on("close", cb);
  }

  join() {
    const push = {
      receive: (status: string, cb: (payload: unknown) => void) => {
        this.joinCallbacks.set(status, cb);
        return push;
      },
    };
    return push;
  }

  leave(): void {}

  triggerJoinOk(payload: unknown = {}): void {
    this.joinCallbacks.get("ok")?.(payload);
  }

  emit(event: string, payload: unknown): void {
    for (const cb of this.handlers.get(event) ?? []) cb(payload);
  }
}

class FakeSocket implements PhoenixSocketLike {
  channels: FakeChannel[] = [];
  connect(): void {}
  disconnect(): void {}
  channel(): Channel {
    const ch = new FakeChannel();
    this.channels.push(ch);
    return ch as unknown as Channel;
  }
  onOpen(): string {
    return "open";
  }
  onClose(): string {
    return "close";
  }
  onError(): string {
    return "error";
  }
}

test("bursts during an initial request get one trailing fetch and scoped stale markers", async () => {
  const env = globalThis as Record<string, unknown>;
  const dom = new Window({ url: "http://localhost:3000/" });
  const previous = {
    window: env.window,
    document: env.document,
    IS_REACT_ACT_ENVIRONMENT: env.IS_REACT_ACT_ENVIRONMENT,
  };
  Object.assign(env, {
    window: dom,
    document: dom.document,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  const root = createRoot(
    dom.document.createElement("div") as unknown as HTMLDivElement,
  );
  const client = new QueryClient();
  const rootKey = ["account", "session", "a", "widgets"];
  const inactive = [...rootKey, "inactive"];
  const other = ["account", "session", "b", "widgets"];
  client.setQueryData(inactive, 1);
  client.setQueryData(other, 2);
  const first = Promise.withResolvers<number>();
  const second = Promise.withResolvers<number>();
  const delayed = [first.promise, second.promise];
  let reads = 0;
  const observer = new QueryObserver(client, {
    queryKey: [...rootKey, "active"],
    queryFn: () => delayed[reads++] ?? Promise.resolve(reads),
  });
  const stop = observer.subscribe(() => {});
  try {
    const config = {
      goodbaseUrl: "http://localhost:4000",
      oauthClientId: "client",
      oauthScopes: "api:read",
      redirectUri: "http://localhost:3000/callback",
    };
    const store = new AuthStore({ config, storage: null });
    await store.setTokens({
      access_token: "token",
      token_type: "Bearer",
      expires_in: 60,
      scope: "api:read",
    });
    const fake = new FakeSocket();
    const socket = createGoodBaseSocket({
      baseUrl: config.goodbaseUrl,
      socketFactory: () => fake,
      fetchSocketToken: async () => "socket-token",
    });
    function Subscriber() {
      useRealtimeInvalidation({
        accountId: "a",
        accountSlug: "alpha",
        resource: "widgets",
        queryKeys: [rootKey],
      });
      return null;
    }
    await act(async () => {
      root.render(
        <QueryClientProvider client={client}>
          <AuthProvider store={store} config={config} queryClient={client}>
            <RealtimeProvider socket={socket}>
              <Subscriber />
              <Subscriber />
            </RealtimeProvider>
          </AuthProvider>
        </QueryClientProvider>,
      );
    });
    const channel = fake.channels[0];
    expect(channel).toBeDefined();
    await act(async () => {
      channel?.triggerJoinOk({ v: 1 });
      for (let i = 0; i < 8; i++) channel?.emit("invalidate", { v: 1 });
      await Bun.sleep(150);
    });
    expect(reads).toBe(1);
    expect(client.getQueryState(inactive)?.isInvalidated).toBe(true);
    expect(client.getQueryState(other)?.isInvalidated).toBe(false);
    await act(async () => {
      first.resolve(1);
      await Bun.sleep(150);
    });
    expect(reads).toBe(2);
    // A new event during that refresh must not cancel it or get lost.
    await act(async () => {
      channel?.emit("invalidate", { v: 1 });
      await Bun.sleep(150);
    });
    expect(reads).toBe(2);
    await act(async () => {
      second.resolve(2);
      await Bun.sleep(150);
    });
    expect(observer.getCurrentResult().data).toBe(3);
    await act(async () => {
      channel?.emit("access_revoked", { v: 1 });
    });
    expect(client.getQueryData(inactive)).toBeUndefined();
    expect(client.getQueryData(other)).toBe(2);
  } finally {
    await act(async () => root.unmount());
    stop();
    client.clear();
    Object.assign(env, previous);
    await dom.close();
  }
});

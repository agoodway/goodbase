import {
  afterEach,
  beforeEach,
  describe,
  expect,
  jest,
  spyOn,
  test,
} from "bun:test";
import {
  type AuthConfig,
  AuthStore,
  type PhoenixSocketLike,
  type StorageLike,
  accountHeaders,
  createGoodBaseSocket,
  goodBaseWebApiV1AccountControllerIndex,
  goodBaseWebApiV1MeControllerShowQueryKey,
  goodbase,
} from "@agoodway/goodbase-api-client";
import { QueryClientProvider, useQuery } from "@tanstack/react-query";
import { Window } from "happy-dom";
import type { Channel } from "phoenix";
import { StrictMode, act, useEffect } from "react";
import { type Root, createRoot } from "react-dom/client";
import { type AuthContextValue, AuthProvider, useAuth } from "./auth";
import {
  AccountProvider,
  Can,
  DashboardProvider,
  type UseChannelResult,
  useAccount,
  useChannelInvalidation,
  useDashboard,
  useDashboardActions,
  useDashboardDrawer,
  useHasScope,
  useMe,
  usePermission,
  useRealtimeInvalidation,
  useRetrieval,
} from "./index";
import { createGoodBaseQueryClient } from "./query_client";
import { RealtimeProvider, useSocketStatus } from "./realtime";
import { useChannel } from "./use_channel";

class MemoryStorage implements StorageLike {
  private readonly map = new Map<string, string>();
  getItem(key: string): string | null {
    return this.map.get(key) ?? null;
  }
  setItem(key: string, value: string): void {
    this.map.set(key, value);
  }
  removeItem(key: string): void {
    this.map.delete(key);
  }
}

class FakeChannel {
  readonly topic: string;
  readonly params: object;
  readonly offCalls: Array<[string, number]> = [];
  leaveCalls = 0;

  private refCounter = 0;
  private handlers = new Map<
    string,
    Array<{ ref: number; cb: (payload: unknown) => void }>
  >();
  private joinCallbacks = new Map<string, (payload: unknown) => void>();

  constructor(topic: string, params: object = {}) {
    this.topic = topic;
    this.params = params;
  }

  on(event: string, cb: (payload: unknown) => void): number {
    this.refCounter += 1;
    const ref = this.refCounter;
    const list = this.handlers.get(event) ?? [];
    list.push({ ref, cb });
    this.handlers.set(event, list);
    return ref;
  }

  queueEvent(event: string, payload: unknown) {
    const pending = this.handlers.get(event) ?? [];
    return () => {
      for (const handler of pending) handler.cb(payload);
    };
  }

  off(event: string, ref: number): void {
    this.offCalls.push([event, ref]);
    const list = this.handlers.get(event) ?? [];
    this.handlers.set(
      event,
      list.filter((entry) => entry.ref !== ref),
    );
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

  push(event: string, payload: unknown) {
    const result = {
      receive: (status: string, cb: (response: unknown) => void) => {
        if (event === status) cb(payload);
        return result;
      },
    };
    return result;
  }
  rejectJoin(reason: unknown) {
    this.joinCallbacks.get("error")?.(reason);
  }

  leave(): void {
    this.leaveCalls += 1;
  }

  triggerJoinOk(payload: unknown = {}): void {
    this.joinCallbacks.get("ok")?.(payload);
  }

  emit(event: string, payload: unknown): void {
    for (const entry of this.handlers.get(event) ?? []) {
      entry.cb(payload);
    }
  }
}

class FakePhoenixSocket implements PhoenixSocketLike {
  connectCalls = 0;
  disconnectCalls = 0;
  channels: FakeChannel[] = [];
  private connected = false;
  private openCallbacks: Array<() => void> = [];
  private closeCallbacks: Array<(event: unknown) => void> = [];
  private errorCallbacks: Array<(event: unknown) => void> = [];

  connect(): void {
    this.connectCalls += 1;
  }

  disconnect(): void {
    this.connected = false;
    this.disconnectCalls += 1;
  }

  isConnected(): boolean {
    return this.connected;
  }

  channel(topic: string, params: object = {}): Channel {
    const ch = new FakeChannel(topic, params);
    this.channels.push(ch);
    return ch as unknown as Channel;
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
}

const TEST_CONFIG: AuthConfig = {
  goodbaseUrl: "http://localhost:4000",
  oauthClientId: "22222222-2222-4222-8222-222222222222",
  oauthScopes: "api:read api:write",
  redirectUri: "http://localhost:3000/auth/callback",
};

function jsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

async function loginStore(store: AuthStore): Promise<void> {
  const url = new URL(await store.startLogin());
  await store.handleCallback(
    new URLSearchParams({
      code: "code-1",
      state: url.searchParams.get("state") ?? "",
      iss: TEST_CONFIG.goodbaseUrl,
    }),
  );
}

describe("@agoodway/goodbase-react providers and hooks", () => {
  let happyWindow: Window;
  let container: HTMLDivElement;
  let root: Root;

  beforeEach(() => {
    happyWindow = new Window({ url: "http://localhost:3000/" });
    (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;
    (globalThis as Record<string, unknown>).window = happyWindow;
    (globalThis as Record<string, unknown>).document = happyWindow.document;
    (globalThis as Record<string, unknown>).HTMLElement =
      happyWindow.HTMLElement;
    const el = happyWindow.document.createElement("div");
    happyWindow.document.body.appendChild(el);
    container = el as unknown as HTMLDivElement;
    root = createRoot(container);
  });

  afterEach(async () => {
    await act(async () => {
      root.unmount();
    });
    await happyWindow.close();
    (globalThis as Record<string, unknown>).window = undefined;
    (globalThis as Record<string, unknown>).document = undefined;
    (globalThis as Record<string, unknown>).HTMLElement = undefined;
  });

  test("dashboard consumers require a provider", async () => {
    function Missing() {
      useDashboard();
      return null;
    }
    const { renderToString } = await import("react-dom/server");
    expect(() => renderToString(<Missing />)).toThrow("DashboardProvider");
  });

  test("dashboard actions use the active account callbacks", async () => {
    const actions: string[] = [];
    function Menu() {
      const { userMenu, onLogout, onSwitchAccount } = useDashboardActions();
      return (
        <button
          type="button"
          onClick={() => {
            userMenu[0]?.onClick();
            onSwitchAccount("beta");
            onLogout();
          }}
        >
          Go
        </button>
      );
    }
    await act(async () =>
      root.render(
        <DashboardProvider
          value={{
            accountSlug: "a",
            accountName: "A",
            accounts: [],
            permissions: [],
            userEmail: "member@example.org",
            pathname: "/",
            navigation: { sections: [], sectionLabel: "Home" },
            socketStatus: "idle",
            unreadCount: 0,
            userMenu: [
              { label: "Settings", onClick: () => actions.push("settings") },
            ],
            onLogout: () => actions.push("logout"),
            onSwitchAccount: (slug) => actions.push(slug),
          }}
        >
          <Menu />
        </DashboardProvider>,
      ),
    );
    act(() => container.querySelector("button")?.click());
    expect(actions).toEqual(["settings", "beta", "logout"]);
  });

  test("drawer moves focus on open, restores it on Escape and cleans up on unmount", async () => {
    function Drawer() {
      const { menuButtonRef, closeButtonRef, drawerOpen, setDrawerOpen } =
        useDashboardDrawer();
      return (
        <>
          <button
            type="button"
            ref={menuButtonRef}
            onClick={() => setDrawerOpen(true)}
          >
            Open
          </button>
          {drawerOpen && (
            <button type="button" ref={closeButtonRef}>
              Close
            </button>
          )}
        </>
      );
    }
    await act(async () => root.render(<Drawer />));
    const open = container.querySelector("button");
    act(() => open?.click());
    expect(document.activeElement?.textContent).toBe("Close");
    act(() => {
      window.dispatchEvent(
        new window.KeyboardEvent("keydown", { key: "Escape" }),
      );
    });
    expect(document.activeElement).toBe(open);
    act(() => open?.click());
    const remove = spyOn(window, "removeEventListener");
    try {
      await act(async () => root.render(null));
      expect(remove).toHaveBeenCalledWith("keydown", expect.any(Function));
    } finally {
      remove.mockRestore();
    }
  });

  test("AuthProvider configures client synchronously before child effects, keeps config stable across inline callbacks, and clears queryClient on logout & expiry", async () => {
    let refreshResult: "ok" | "fail" = "ok";
    const mockFetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
      const url = String(input);
      const params = new URLSearchParams(String(init?.body ?? ""));
      if (url.endsWith("/oauth/token")) {
        if (params.get("grant_type") === "authorization_code") {
          return jsonResponse({
            access_token: "at_1",
            refresh_token: "rt_1",
            token_type: "Bearer",
            expires_in: 3600,
          });
        }
        if (refreshResult === "fail") {
          return jsonResponse({ error: "invalid_grant" }, 400);
        }
        return jsonResponse({
          access_token: "at_2",
          refresh_token: "rt_2",
          token_type: "Bearer",
          expires_in: 3600,
        });
      }
      return jsonResponse({});
    }) as typeof globalThis.fetch;

    const store = new AuthStore({
      config: TEST_CONFIG,
      storage: new MemoryStorage(),
      fetch: mockFetch,
    });
    await loginStore(store);

    const queryClient = createGoodBaseQueryClient();
    queryClient.setQueryData(["accounts"], [{ slug: "acme" }]);

    const authHolder: { value: AuthContextValue | null } = { value: null };
    const seenAuthHeaders: Array<string | null> = [];
    const originalGlobalFetch = globalThis.fetch;
    let respondWithStatus = 200;

    globalThis.fetch = (async (
      input: RequestInfo | URL,
      init?: RequestInit,
    ) => {
      const request =
        input instanceof Request ? input : new Request(input, init);
      seenAuthHeaders.push(request.headers.get("authorization"));
      return jsonResponse(
        respondWithStatus === 200
          ? { data: [] }
          : { errors: { detail: "Unauthorized" } },
        respondWithStatus,
      );
    }) as typeof globalThis.fetch;

    function Child() {
      authHolder.value = useAuth();
      useEffect(() => {
        void goodBaseWebApiV1AccountControllerIndex();
      }, []);
      return <span>{authHolder.value.state.status}</span>;
    }

    let expiredCount = 0;
    try {
      await act(async () => {
        root.render(
          <AuthProvider
            store={store}
            config={TEST_CONFIG}
            queryClient={queryClient}
            onAuthExpired={() => {
              expiredCount += 1;
            }}
          >
            <Child />
          </AuthProvider>,
        );
      });

      expect(seenAuthHeaders).toEqual(["Bearer at_1"]);

      await act(async () => {
        root.render(
          <AuthProvider
            store={store}
            config={TEST_CONFIG}
            queryClient={queryClient}
            onAuthExpired={() => {
              expiredCount += 10;
            }}
          >
            <Child />
          </AuthProvider>,
        );
      });

      refreshResult = "fail";
      respondWithStatus = 401;
      await act(async () => {
        await goodBaseWebApiV1AccountControllerIndex();
      });

      expect(expiredCount).toBe(10);
      expect(store.getState().status).toBe("unauthenticated");
      expect(queryClient.getQueryData(["accounts"])).toBeUndefined();

      await act(async () => {
        await loginStore(store);
      });
      queryClient.setQueryData(["accounts"], [{ slug: "acme" }]);
      expect(queryClient.getQueryData(["accounts"])).toBeDefined();

      await act(async () => {
        await authHolder.value?.logout();
      });
      expect(queryClient.getQueryData(["accounts"])).toBeUndefined();
      expect(store.getState().status).toBe("unauthenticated");
    } finally {
      globalThis.fetch = originalGlobalFetch;
    }
  });

  test("cold hydration stops after three retries and resumes when online", async () => {
    const storage = new MemoryStorage();
    storage.setItem("goodbase:oauth:refresh_token", "persisted");
    const attempts: number[] = [];
    const store = new AuthStore({
      config: TEST_CONFIG,
      storage,
      fetch: (async () => {
        attempts.push(Date.now());
        return attempts.length <= 4
          ? jsonResponse({}, 503)
          : jsonResponse({ access_token: "new" });
      }) as unknown as typeof fetch,
    });
    jest.useFakeTimers({ now: 0 });
    try {
      await act(async () => {
        root.render(
          <AuthProvider
            store={store}
            config={TEST_CONFIG}
            queryClient={createGoodBaseQueryClient()}
          >
            <span />
          </AuthProvider>,
        );
      });
      for (const delay of [1000, 2000, 4000, 60_000]) {
        await act(async () => {
          jest.advanceTimersByTime(delay);
        });
      }
      expect(attempts).toEqual([0, 1000, 3000, 7000]);
      expect(store.getState()).toMatchObject({
        status: "loading",
        refreshRetryable: true,
      });
      await act(async () => {
        happyWindow.dispatchEvent(new happyWindow.Event("online"));
      });
      expect(attempts).toHaveLength(5);
      expect(store.getAccessToken()).toBe("new");
    } finally {
      jest.useRealTimers();
    }
  });

  test("returning to a tab after a server outage retries only pending hydration", async () => {
    const storage = new MemoryStorage();
    storage.setItem("goodbase:oauth:refresh_token", "persisted");
    let attempts = 0;
    const store = new AuthStore({
      config: TEST_CONFIG,
      storage,
      fetch: (async () =>
        ++attempts === 1
          ? jsonResponse({}, 503)
          : jsonResponse({ access_token: "new" })) as unknown as typeof fetch,
    });
    await act(async () => {
      root.render(
        <AuthProvider
          store={store}
          config={TEST_CONFIG}
          queryClient={createGoodBaseQueryClient()}
        >
          <span />
        </AuthProvider>,
      );
    });
    expect(store.getState().refreshRetryable).toBe(true);
    const focus = () => {
      happyWindow.dispatchEvent(new happyWindow.Event("focus"));
    };
    await act(focus);
    expect(store.getAccessToken()).toBe("new");
    await act(focus);
    expect(attempts).toBe(2);
  });

  test("a recovered session refetches active 401 reads, not 403s or explicit search POSTs", async () => {
    const queryClient = createGoodBaseQueryClient();
    let recovered = false;
    const store = new AuthStore({
      config: TEST_CONFIG,
      storage: new MemoryStorage(),
      fetch: (async () =>
        recovered
          ? jsonResponse({ access_token: "new" })
          : jsonResponse({}, 503)) as unknown as typeof fetch,
    });
    await store.setTokens({
      access_token: "old",
      refresh_token: "persisted",
      expires_in: 60,
      token_type: "Bearer",
    });
    const requests: string[] = [];
    const body = Promise.withResolvers<string>();
    let denied = 0;
    let retrieve: () => Promise<unknown>;
    function Probe() {
      useMe();
      useQuery({
        queryKey: ["late"],
        queryFn: async () =>
          (await goodBaseWebApiV1AccountControllerIndex({ throwOnError: true }))
            .data,
      });
      useQuery({
        queryKey: ["forbidden"],
        queryFn: async () => {
          denied++;
          throw { status: 403 };
        },
      });
      const search = useRetrieval({ accountSlug: "acme" });
      retrieve = () => search.mutateAsync({ q: "billing" });
      return null;
    }
    await act(async () => {
      root.render(
        <QueryClientProvider client={queryClient}>
          <AuthProvider
            store={store}
            config={TEST_CONFIG}
            queryClient={queryClient}
            clientConfig={{
              fetch: (async (request: Request) => {
                const path = new URL(request.url).pathname;
                requests.push(`${request.method} ${path}`);
                if (request.headers.get("authorization") === "Bearer new")
                  return jsonResponse({
                    data: path.endsWith("/accounts") ? [] : { id: "member" },
                  });
                const response = jsonResponse({}, 401);
                if (path.endsWith("/accounts"))
                  response.text = () => body.promise;
                return response;
              }) as typeof fetch,
            }}
          >
            <Probe />
          </AuthProvider>
        </QueryClientProvider>,
      );
    });
    const key = ["goodbase", "me"];
    const error = queryClient.getQueryState(key)?.error;
    expect(error).toMatchObject({ status: 401 });
    let inactive = 0;
    await expect(
      queryClient.fetchQuery({
        queryKey: ["inactive"],
        queryFn: async () => {
          inactive++;
          throw error;
        },
      }),
    ).rejects.toBe(error);
    await act(async () => {
      await expect(retrieve()).rejects.toMatchObject({ status: 401 });
    });
    expect(store.getState().refreshRetryable).toBe(true);
    recovered = true;
    await act(async () => {
      happyWindow.dispatchEvent(new happyWindow.Event("focus"));
    });
    expect(queryClient.getQueryData(key)).toEqual({ data: { id: "member" } });
    await act(async () => body.resolve("Unauthorized"));
    await act(async () => {
      await Bun.sleep(5);
    });
    expect(queryClient.getQueryData(["late"])).toEqual({ data: [] });
    expect(denied).toBe(1);
    expect(inactive).toBe(1);
    expect(requests).toEqual([
      "GET /api/v1/me",
      "GET /api/v1/accounts",
      "POST /api/v1/search/retrieve",
      "GET /api/v1/me",
      "GET /api/v1/accounts",
    ]);
  });

  test("a 401 expires an access-only session and notifies both expiry hooks", async () => {
    const store = new AuthStore({ config: TEST_CONFIG, storage: null });
    await store.setTokens({
      access_token: "old",
      expires_in: 60,
      token_type: "Bearer",
    });
    const expired: string[] = [];
    const unauthorized = async () => jsonResponse({}, 401);
    await act(async () => {
      root.render(
        <AuthProvider
          store={store}
          config={TEST_CONFIG}
          queryClient={createGoodBaseQueryClient()}
          clientConfig={{
            fetch: unauthorized as unknown as typeof fetch,
            onAuthExpired: () => expired.push("client"),
          }}
          onAuthExpired={() => expired.push("provider")}
        >
          <span />
        </AuthProvider>,
      );
    });
    await act(async () => {
      await goodBaseWebApiV1AccountControllerIndex();
    });
    expect(expired.sort()).toEqual(["client", "provider"]);
    expect(store.getState().status).toBe("unauthenticated");
    expect(store.getState().error).toContain("session expired");
  });

  test("a late 401 refresh after explicit logout does not trigger the expiry hook", async () => {
    const started = Promise.withResolvers<void>();
    const pending = Promise.withResolvers<Response>();
    const store = new AuthStore({
      config: TEST_CONFIG,
      storage: new MemoryStorage(),
      fetch: (async (input: RequestInfo | URL) => {
        if (String(input).endsWith("/oauth/revoke")) return jsonResponse({});
        started.resolve();
        return pending.promise;
      }) as typeof fetch,
    });
    await store.setTokens({
      access_token: "old",
      refresh_token: "persisted",
      expires_in: 60,
      token_type: "Bearer",
    });
    let expired = 0;
    await act(async () => {
      root.render(
        <AuthProvider
          store={store}
          config={TEST_CONFIG}
          queryClient={createGoodBaseQueryClient()}
          clientConfig={{
            fetch: (async () =>
              jsonResponse({}, 401)) as unknown as typeof fetch,
          }}
          onAuthExpired={() => expired++}
        >
          <span />
        </AuthProvider>,
      );
    });
    await act(async () => {
      const request = goodBaseWebApiV1AccountControllerIndex();
      await started.promise;
      await store.logout();
      pending.reject(new TypeError("offline"));
      expect((await request).response?.status).toBe(401);
    });
    expect(expired).toBe(0);
    expect(store.getState().refreshRetryable).toBeFalsy();
    expect(store.getState().status).toBe("unauthenticated");
  });

  test("a socket token 401 with offline refresh keeps the session and cache until reconnect", async () => {
    const storage = new MemoryStorage();
    const queryClient = createGoodBaseQueryClient();
    const key = ["account", "session", "a", "widgets"];
    queryClient.setQueryData(key, "cached");
    let attempts = 0;
    let expired = 0;
    const store = new AuthStore({
      config: TEST_CONFIG,
      storage,
      fetch: (async () => {
        if (++attempts === 1) return jsonResponse({}, 503);
        if (attempts === 2) throw new TypeError("offline");
        return jsonResponse({ access_token: "new", refresh_token: "rotated" });
      }) as unknown as typeof fetch,
    });
    await store.setTokens({
      access_token: "old",
      refresh_token: "persisted",
      expires_in: 60,
      token_type: "Bearer",
      scope: "api:read",
    });
    const identity = store.getIdentityVersion();
    const socket = new FakePhoenixSocket();
    function Probe() {
      const live = useRealtimeInvalidation({
        accountId: "a",
        accountSlug: "alpha",
        resource: "widgets",
        queryKeys: [key],
      });
      return <span>{live.status}</span>;
    }
    await act(async () => {
      root.render(
        <AuthProvider
          store={store}
          queryClient={queryClient}
          config={TEST_CONFIG}
          onAuthExpired={() => expired++}
          clientConfig={{
            fetch: (async (request: Request) =>
              request.url.endsWith("/socket_token") &&
              request.headers.get("authorization") === "Bearer new"
                ? jsonResponse({ data: { token: "socket" } })
                : jsonResponse({}, 401)) as typeof fetch,
          }}
        >
          <QueryClientProvider client={queryClient}>
            <RealtimeProvider socketOptions={{ socketFactory: () => socket }}>
              <Probe />
            </RealtimeProvider>
          </QueryClientProvider>
        </AuthProvider>,
      );
    });
    expect(attempts).toBe(1);
    expect(expired).toBe(0);
    expect(store.getState().refreshRetryable).toBe(true);
    expect(store.getState().status).toBe("authenticated");
    expect(store.getIdentityVersion()).toBe(identity);
    expect(storage.getItem("goodbase:oauth:refresh_token")).toBe("persisted");
    expect(container.textContent).toBe("recovering");
    expect(queryClient.getQueryData(key)).toBe("cached");

    const fetchQuery = () =>
      queryClient.fetchQuery({
        queryKey: key,
        staleTime: 0,
        queryFn: () =>
          goodBaseWebApiV1AccountControllerIndex({ throwOnError: true }),
      });
    await act(async () => {
      await expect(fetchQuery()).rejects.toMatchObject({ status: 401 });
    });
    expect(attempts).toBe(2);
    expect(container.textContent).toBe("recovering");
    expect(queryClient.getQueryData(key)).toBe("cached");

    await act(async () => {
      happyWindow.dispatchEvent(new happyWindow.Event("focus"));
    });
    expect(store.getAccessToken()).toBe("new");
    expect(store.getState().refreshRetryable).toBeFalsy();
    expect(storage.getItem("goodbase:oauth:refresh_token")).toBe("rotated");
    expect(socket.connectCalls).toBe(1);
    expect(attempts).toBe(3);
    expect(socket.channels).toHaveLength(1);
    expect(socket.channels[0]?.leaveCalls).toBe(0);
    queryClient.setQueryData(key, "fresh");
    await act(async () => {
      socket.emitOpen();
      socket.channels[0]?.triggerJoinOk({ v: 1 });
      await Bun.sleep(140);
    });
    expect(container.textContent).toBe("live");
    expect(queryClient.getQueryState(key)?.isInvalidated).toBe(true);

    await act(async () => {
      await expect(fetchQuery()).rejects.toMatchObject({ status: 401 });
    });
    expect(container.textContent).toBe("denied");
    expect(socket.channels[0]?.leaveCalls).toBe(1);
    expect(queryClient.getQueryData(key)).toBeUndefined();
  });

  test("RealtimeProvider connects only while authenticated, ignores token rotation, and disconnects on logout and unmount", async () => {
    let tokenSeq = 0;
    const mockFetch = (async (input: RequestInfo | URL) => {
      const url = String(input);
      if (url.endsWith("/oauth/token")) {
        tokenSeq += 1;
        return jsonResponse({
          access_token: `at_${tokenSeq}`,
          refresh_token: `rt_${tokenSeq}`,
          token_type: "Bearer",
          expires_in: 3600,
        });
      }
      return jsonResponse({});
    }) as typeof globalThis.fetch;

    const store = new AuthStore({
      config: TEST_CONFIG,
      storage: new MemoryStorage(),
      fetch: mockFetch,
    });
    const queryClient = createGoodBaseQueryClient();

    const holder: { fake: FakePhoenixSocket | null } = { fake: null };
    let socketTokenCalls = 0;
    const gbSocket = createGoodBaseSocket({
      baseUrl: TEST_CONFIG.goodbaseUrl,
      fetchSocketToken: async () => {
        socketTokenCalls += 1;
        return `sock_${socketTokenCalls}`;
      },
      socketFactory: () => {
        holder.fake = new FakePhoenixSocket();
        return holder.fake;
      },
    });

    let latestStatus = "";
    function StatusProbe() {
      latestStatus = useSocketStatus();
      return <span>{latestStatus}</span>;
    }

    await act(async () => {
      root.render(
        <AuthProvider
          store={store}
          config={TEST_CONFIG}
          queryClient={queryClient}
        >
          <RealtimeProvider socket={gbSocket}>
            <StatusProbe />
          </RealtimeProvider>
        </AuthProvider>,
      );
    });

    expect(socketTokenCalls).toBe(0);
    expect(holder.fake?.connectCalls).toBe(0);

    await act(async () => {
      await loginStore(store);
    });
    expect(socketTokenCalls).toBe(1);
    expect(holder.fake?.connectCalls).toBe(1);

    await act(async () => {
      holder.fake?.emitOpen();
    });
    expect(latestStatus).toBe("open");

    await act(async () => {
      const rotated = await store.refreshAccessToken();
      expect(rotated).toBe("at_2");
    });
    expect(socketTokenCalls).toBe(1);
    expect(holder.fake?.connectCalls).toBe(1);
    expect(latestStatus).toBe("open");

    queryClient.setQueryData(["private"], "first identity");
    await act(async () => {
      await store.setApiKey("new-key");
    });
    expect(queryClient.getQueryData(["private"])).toBeUndefined();
    expect(socketTokenCalls).toBe(1);
    expect(latestStatus).toBe("closed");
    queryClient.setQueryData(["private"], "second identity");
    await act(async () => {
      await store.setTokens({
        access_token: "next",
        token_type: "Bearer",
        expires_in: 3600,
      });
    });
    expect(queryClient.getQueryData(["private"])).toBeUndefined();
    expect(socketTokenCalls).toBe(2);

    const disconnectsBeforeLogout = holder.fake?.disconnectCalls ?? 0;
    await act(async () => {
      await store.logout();
    });
    expect((holder.fake?.disconnectCalls ?? 0) > disconnectsBeforeLogout).toBe(
      true,
    );
    expect(latestStatus).toBe("closed");

    await act(async () => {
      await loginStore(store);
    });
    const disconnectsBeforeUnmount = holder.fake?.disconnectCalls ?? 0;
    await act(async () => {
      root.unmount();
    });
    expect((holder.fake?.disconnectCalls ?? 0) > disconnectsBeforeUnmount).toBe(
      true,
    );
    root = createRoot(container);
  });

  test("useChannel joins topic, dispatches events and onJoin, and cleans up with off + leave on topic change and unmount", async () => {
    const store = new AuthStore({
      config: TEST_CONFIG,
      storage: new MemoryStorage(),
      fetch: (async () =>
        jsonResponse({})) as unknown as typeof globalThis.fetch,
    });
    const queryClient = createGoodBaseQueryClient();

    const holder: { fake: FakePhoenixSocket | null } = { fake: null };
    const gbSocket = createGoodBaseSocket({
      baseUrl: TEST_CONFIG.goodbaseUrl,
      fetchSocketToken: async () => "sock_1",
      socketFactory: () => {
        holder.fake = new FakePhoenixSocket();
        return holder.fake;
      },
    });

    const receivedEvents: unknown[] = [];
    const joinPayloads: unknown[] = [];
    let latestJoinState = "";

    function ChannelProbe({ topic }: { topic: string | null }) {
      const { joinState } = useChannel(
        topic,
        {
          notification: (payload) => receivedEvents.push(payload),
        },
        {
          onJoin: (resp) => joinPayloads.push(resp),
        },
      );
      latestJoinState = joinState;
      return <span>{joinState}</span>;
    }

    const renderWithTopic = async (topic: string | null) => {
      await act(async () => {
        root.render(
          <AuthProvider
            store={store}
            config={TEST_CONFIG}
            queryClient={queryClient}
          >
            <RealtimeProvider socket={gbSocket}>
              <ChannelProbe topic={topic} />
            </RealtimeProvider>
          </AuthProvider>,
        );
      });
    };

    await renderWithTopic("notifications:acme");
    expect(latestJoinState).toBe("joining");
    const firstChannel = holder.fake?.channels[0];
    expect(firstChannel?.topic).toBe("notifications:acme");

    await act(async () => {
      firstChannel?.triggerJoinOk({ unread_count: 25 });
      firstChannel?.emit("notification", { id: "n1", unread_count: 26 });
    });
    expect(latestJoinState).toBe("joined");
    expect(joinPayloads).toEqual([{ unread_count: 25 }]);
    expect(receivedEvents).toEqual([{ id: "n1", unread_count: 26 }]);

    const deliverLate = firstChannel?.queueEvent("notification", {
      unread_count: 99,
    });
    await renderWithTopic("notifications:beta");
    deliverLate?.();
    expect(receivedEvents).toHaveLength(1);
    expect(firstChannel?.offCalls).toEqual([["notification", 1]]);
    expect(firstChannel?.leaveCalls).toBe(1);

    const secondChannel = holder.fake?.channels[1];
    expect(secondChannel?.topic).toBe("notifications:beta");

    await act(async () => {
      root.unmount();
    });
    expect(secondChannel?.offCalls).toEqual([["notification", 1]]);
    expect(secondChannel?.leaveCalls).toBe(1);
    root = createRoot(container);
  });

  test("client defaults, account, scopes, and permission gates follow the chosen account", async () => {
    const queryClient = createGoodBaseQueryClient();
    const store = new AuthStore({ config: TEST_CONFIG, storage: null });
    await store.setTokens({
      access_token: "oauth-token",
      token_type: "Bearer",
      expires_in: 3600,
    });
    const seen: Request[] = [];
    let permissions = ["read"];
    const fetcher = (async (req: Request) => {
      seen.push(req);
      const slug = req.headers.get("x-goodbase-account");
      return jsonResponse({
        data: {
          account: { id: `id-${slug}`, slug },
          user: { id: "u1" },
          owner: true,
          permissions: slug === "acme" ? permissions : [],
          principal_kind: "user",
          credential: { kind: "human_oauth", scopes: ["api:read"] },
        },
      });
    }) as unknown as typeof fetch;
    let change: (slug: string) => void = () => {};
    function Probe() {
      const account = useAccount();
      const me = useMe();
      const read = usePermission(["read", "write"], { mode: "any" });
      const scope = useHasScope("api:read");
      change = account.switchAccount;
      return (
        <Can permission="read" scope="api:read" fallback="hidden">
          {read && scope && me.data?.data.account.slug}
        </Can>
      );
    }
    await act(async () => {
      root.render(
        <QueryClientProvider client={queryClient}>
          <AuthProvider
            config={TEST_CONFIG}
            store={store}
            queryClient={queryClient}
            clientConfig={{ fetch: fetcher, headers: { "x-test": "passed" } }}
          >
            <AccountProvider accountSlug="acme">
              <Probe />
            </AccountProvider>
          </AuthProvider>
        </QueryClientProvider>,
      );
    });
    await act(async () => {
      await Bun.sleep(5);
    });
    expect(container.textContent).toBe("acme");
    const key = goodBaseWebApiV1MeControllerShowQueryKey({
      headers: accountHeaders("acme"),
    });
    expect(queryClient.getQueryState(key)?.status).toBe("success");
    expect(seen).toHaveLength(1);
    expect(seen[0]?.headers.get("x-test")).toBe("passed");
    const scoped = goodbase.goodBaseWebApiV1MeControllerShow.queryOptions(
      { userId: "u1", accountId: "id-acme", accountSlug: "acme" },
      {},
    );
    await act(async () => {
      queryClient.setQueryData(
        scoped.queryKey,
        (prior) =>
          prior && {
            data: { ...prior.data, permissions: [] },
          },
      );
      await Bun.sleep(5);
    });
    expect(container.textContent).toBe("hidden");
    await act(async () => {
      await queryClient.invalidateQueries({ queryKey: scoped.queryKey });
      await Bun.sleep(5);
    });
    expect(container.textContent).toBe("acme");
    permissions = [];
    await act(async () => {
      await queryClient.invalidateQueries({ queryKey: key });
      await Bun.sleep(5);
    });
    expect(container.textContent).toBe("hidden");
    expect(queryClient.getQueryData(scoped.queryKey)?.data.permissions).toEqual(
      [],
    );
    permissions = ["read"];
    await act(async () => {
      await queryClient.invalidateQueries({ queryKey: key });
      await Bun.sleep(5);
    });
    expect(container.textContent).toBe("acme");
    await act(async () => {
      change("other");
    });
    await act(async () => {
      await Bun.sleep(5);
    });
    expect(container.textContent).toBe("hidden");
    expect(seen.map((req) => req.headers.get("x-goodbase-account"))).toEqual([
      "acme",
      "acme",
      "acme",
      "acme",
      "other",
    ]);
  });

  test("a service account key reads its own account without a user, role or account header", async () => {
    const queryClient = createGoodBaseQueryClient();
    const store = new AuthStore({ config: TEST_CONFIG, storage: null });
    await store.setApiKey("sk_sa_test");
    const seen: Request[] = [];
    const fetcher = (async (request: Request) => {
      seen.push(request);
      return jsonResponse({
        data: {
          principal_kind: "service_account",
          user: null,
          service_account: { id: "sa1", name: "Export" },
          credential: { kind: "api_key", scopes: ["api:read"] },
          account: { id: "a1", slug: "acme" },
          owner: false,
          permissions: ["files:view"],
        },
      });
    }) as unknown as typeof fetch;
    function Probe() {
      const { scope, role, scopes, permissions } = useAccount();
      return (
        <span>
          {JSON.stringify([scope, role, [...scopes], [...permissions]])}
        </span>
      );
    }
    await act(async () => {
      root.render(
        <QueryClientProvider client={queryClient}>
          <AuthProvider
            config={TEST_CONFIG}
            store={store}
            queryClient={queryClient}
            clientConfig={{ fetch: fetcher }}
          >
            <AccountProvider accountSlug="acme">
              <Probe />
            </AccountProvider>
          </AuthProvider>
        </QueryClientProvider>,
      );
    });
    await act(async () => {
      await Bun.sleep(5);
    });
    expect(container.textContent).toBe(
      JSON.stringify([null, null, ["api:read"], ["files:view"]]),
    );
    expect(seen).toHaveLength(1);
    expect(seen[0]?.headers.get("authorization")).toBe("Bearer sk_sa_test");
    expect(seen[0]?.headers.has("x-goodbase-account")).toBe(false);
  });

  test("channel events change without rejoining, invalidate queries, and expose async replies and errors", async () => {
    const queryClient = createGoodBaseQueryClient();
    queryClient.setQueryData(["todos"], []);
    const store = new AuthStore({ config: TEST_CONFIG, storage: null });
    const fake = new FakePhoenixSocket();
    const socket = createGoodBaseSocket({
      baseUrl: TEST_CONFIG.goodbaseUrl,
      socketFactory: () => fake,
    });
    const holder: { result?: UseChannelResult } = {};
    const events: unknown[] = [];
    function Probe({ event }: { event: string }) {
      holder.result = useChannel("custom", {
        [event]: (payload) => events.push(payload),
      });
      useChannelInvalidation("updates", { changed: [["todos"]] });
      return null;
    }
    const render = async (event: string) =>
      act(async () => {
        root.render(
          <QueryClientProvider client={queryClient}>
            <AuthProvider
              config={TEST_CONFIG}
              store={store}
              queryClient={queryClient}
            >
              <RealtimeProvider socket={socket}>
                <Probe event={event} />
              </RealtimeProvider>
            </AuthProvider>
          </QueryClientProvider>,
        );
      });
    await render("a");
    await render("b");
    expect(fake.channels).toHaveLength(2);
    const ch = fake.channels[0];
    await act(async () => {
      ch?.triggerJoinOk();
      ch?.emit("a", 1);
      ch?.emit("b", 2);
      fake.channels[1]?.emit("changed", {});
    });
    expect(events).toEqual([2]);
    expect(queryClient.getQueryState(["todos"])?.isInvalidated).toBe(true);
    if (!holder.result) throw new Error("Missing channel result");
    expect(await holder.result.push("ok", { id: 1 })).toEqual({ id: 1 });
    await expect(
      holder.result.push("error", { reason: "bad" }),
    ).rejects.toEqual({
      reason: "bad",
    });
    await expect(holder.result.push("timeout", {})).rejects.toThrow(
      "timed out",
    );
    await act(async () => {
      ch?.rejectJoin("denied");
    });
    expect(holder.result.status).toEqual("error");
    expect(holder.result.error).toBe("denied");
  });

  for (const [credential, live] of [
    ["api:read", true],
    ["api:write", false],
    ["service_account", false],
    ["admin", false],
  ] as const) {
    test(`realtime invalidation with ${credential} ${live ? "subscribes" : "stays idle"}`, async () => {
      const client = createGoodBaseQueryClient();
      const store = new AuthStore({ config: TEST_CONFIG, storage: null });
      if (credential === "service_account" || credential === "admin")
        await store.setApiKey("key", credential);
      else
        await store.setTokens({
          access_token: "token",
          token_type: "Bearer",
          expires_in: 3600,
          scope: credential,
        });
      const fake = new FakePhoenixSocket();
      let socketTokens = 0;
      const socket = createGoodBaseSocket({
        baseUrl: TEST_CONFIG.goodbaseUrl,
        socketFactory: () => fake,
        fetchSocketToken: async () => {
          socketTokens++;
          return "token";
        },
      });
      const key = ["account", "session", "a", "widgets"];
      client.setQueryData(key, 42);
      function Probe() {
        const { status } = useRealtimeInvalidation({
          accountId: "a",
          accountSlug: "alpha",
          resource: "widgets",
          queryKeys: [key],
        });
        return <span>{status}</span>;
      }
      await act(async () => {
        root.render(
          <QueryClientProvider client={client}>
            <AuthProvider
              store={store}
              config={TEST_CONFIG}
              queryClient={client}
            >
              <RealtimeProvider socket={socket}>
                <Probe />
              </RealtimeProvider>
            </AuthProvider>
          </QueryClientProvider>,
        );
      });
      expect(container.textContent).toBe(live ? "recovering" : "idle");
      expect(fake.channels.map(({ topic }) => topic)).toEqual(
        live ? ["app:changes:alpha:widgets"] : [],
      );
      expect(socketTokens).toBe(live ? 1 : 0);
      expect(client.getQueryData(key)).toBe(42);
    });
  }

  test("realtime subscribers share a join, catch up after rejoin and purge on denial", async () => {
    const client = createGoodBaseQueryClient();
    const store = new AuthStore({
      config: TEST_CONFIG,
      storage: new MemoryStorage(),
    });
    await store.setTokens({
      access_token: "token",
      token_type: "Bearer",
      expires_in: 3600,
      scope: "api:read",
    });
    const fake = new FakePhoenixSocket();
    const socket = createGoodBaseSocket({
      baseUrl: TEST_CONFIG.goodbaseUrl,
      socketFactory: () => fake,
      fetchSocketToken: async () => "test",
    });
    const key = ["account", "session", "a", "widgets"];
    function Probe() {
      const live = useRealtimeInvalidation({
        accountId: "a",
        accountSlug: "alpha",
        resource: "widgets",
        queryKeys: [[...key]],
      });
      return <span>{live.status}</span>;
    }
    const render = (enabled: boolean) =>
      act(async () => {
        root.render(
          <StrictMode>
            <QueryClientProvider client={client}>
              <AuthProvider
                store={store}
                config={TEST_CONFIG}
                queryClient={client}
              >
                <RealtimeProvider socket={socket} enabled={enabled}>
                  <Probe />
                  <Probe />
                </RealtimeProvider>
              </AuthProvider>
            </QueryClientProvider>
          </StrictMode>,
        );
      });
    await render(false);
    expect(fake.channels).toHaveLength(0);
    await render(true);
    await render(true);
    expect(fake.channels).toHaveLength(1);
    const ch = fake.channels[0];
    expect(ch?.params).toEqual({ v: 1, account_id: "a" });
    for (let i = 0; i < 2; i++) {
      client.setQueryData(key, 42);
      await act(async () => {
        ch?.triggerJoinOk({ v: 1 });
        await Bun.sleep(140);
      });
      expect(client.getQueryState(key)?.isInvalidated).toBe(true);
    }
    await act(async () => {
      ch?.emit("access_revoked", { v: 1 });
      ch?.triggerJoinOk({ v: 1 });
    });
    expect(container.textContent).toBe("denieddenied");
    expect(ch?.leaveCalls).toBe(1);
    expect(client.getQueryData(key)).toBeUndefined();
    await act(async () => {
      await store.setTokens({
        access_token: "replacement",
        token_type: "Bearer",
        expires_in: 3600,
        scope: "api:read",
      });
    });
    const fresh = fake.channels.at(-1);
    expect(fresh).not.toBe(ch);
    client.setQueryData(key, 43);
    await act(async () => {
      ch?.emit("access_revoked", { v: 1 });
      fresh?.triggerJoinOk({ v: 1 });
    });
    expect(container.textContent).toBe("livelive");
    expect(client.getQueryData(key)).toBe(43);
    await act(async () => {
      await client
        .fetchQuery({
          queryKey: key,
          staleTime: 0,
          queryFn: async () => {
            throw { status: 403 };
          },
        })
        .catch(() => {});
    });
    expect(container.textContent).toBe("denieddenied");
    expect(client.getQueryData(key)).toBeUndefined();
  });

  test("disabled realtime suppresses joins while OAuth options reach custom navigation", async () => {
    const queryClient = createGoodBaseQueryClient();
    const store = new AuthStore({
      config: TEST_CONFIG,
      storage: new MemoryStorage(),
    });
    await store.setTokens({
      access_token: "token",
      token_type: "Bearer",
      expires_in: 3600,
      scope: "api:read",
    });
    const fake = new FakePhoenixSocket();
    let url = "";
    function Child() {
      const auth = useAuth();
      useChannel("disabled", {});
      useEffect(() => {
        void auth.startLogin("/");
      }, [auth.startLogin]);
      return null;
    }
    await act(async () => {
      root.render(
        <AuthProvider
          config={TEST_CONFIG}
          queryClient={queryClient}
          store={store}
          oauthOptions={{ resource: null, extraParams: { prompt: "login" } }}
          navigate={(to) => {
            url = to;
          }}
        >
          <RealtimeProvider
            enabled={false}
            socketOptions={{
              socketFactory: () => fake,
              fetchSocketToken: async () => "no",
            }}
          >
            <Child />
          </RealtimeProvider>
        </AuthProvider>,
      );
    });
    await Bun.sleep(5);
    expect(new URL(url).searchParams.get("prompt")).toBe("login");
    expect(new URL(url).searchParams.has("resource")).toBe(false);
    expect(fake.connectCalls).toBe(0);
    expect(fake.channels).toHaveLength(0);
  });
});

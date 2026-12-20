import { describe, expect, test } from "bun:test";
import {
  type AuthConfig,
  AuthStore,
  type StorageLike,
  mapOAuthErrorMessage,
  sanitizeReturnTo,
} from "./auth_store";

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
  values(): string[] {
    return [...this.map.values()];
  }
  asyncAdapter() {
    return {
      getItem: async (key: string) => this.getItem(key),
      setItem: async (key: string, value: string) => this.setItem(key, value),
      removeItem: async (key: string) => this.removeItem(key),
    };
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

describe("AuthStore", () => {
  test("sanitizeReturnTo rejects protocol-relative, external, backslash, and control-char paths", () => {
    expect(sanitizeReturnTo("/accounts/acme/files")).toBe(
      "/accounts/acme/files",
    );
    expect(sanitizeReturnTo("/accounts/acme/files?tab=1#top")).toBe(
      "/accounts/acme/files?tab=1#top",
    );
    expect(sanitizeReturnTo("//evil.example/phish")).toBeNull();
    expect(sanitizeReturnTo("https://evil.example")).toBeNull();
    expect(sanitizeReturnTo("/\\evil.example")).toBeNull();
    expect(sanitizeReturnTo("/accounts\\acme")).toBeNull();
    expect(sanitizeReturnTo("/accounts/acme\r\nSet-Cookie: x=1")).toBeNull();
    expect(sanitizeReturnTo("/accounts/acme\u0000")).toBeNull();
    expect(sanitizeReturnTo("/accounts/acme\u007f")).toBeNull();
    expect(sanitizeReturnTo(null)).toBeNull();
  });

  test("full PKCE login + RFC 9207 iss validation + refresh + logout revocation", async () => {
    const storage = new MemoryStorage();
    const requests: Array<{ url: string; params: URLSearchParams }> = [];

    const mockFetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
      const url = String(input);
      const params = new URLSearchParams(String(init?.body ?? ""));
      requests.push({ url, params });

      if (url.endsWith("/oauth/token")) {
        if (params.get("grant_type") === "authorization_code") {
          return jsonResponse({
            access_token: "at_memory_only",
            refresh_token: "rt_session_only",
            token_type: "Bearer",
            expires_in: 3600,
            scope: "api:read api:write",
          });
        }
        if (params.get("grant_type") === "refresh_token") {
          return jsonResponse({
            access_token: "at_refreshed",
            refresh_token: "rt_rotated",
            token_type: "Bearer",
            expires_in: 3600,
          });
        }
      }

      if (url.endsWith("/oauth/revoke")) {
        return jsonResponse({}, 200);
      }

      throw new Error(`Unexpected request to ${url}`);
    }) as typeof globalThis.fetch;

    const store = new AuthStore({
      config: TEST_CONFIG,
      storage,
      fetch: mockFetch,
    });

    const authorizeUrl = new URL(
      await store.startLogin("/accounts/acme/notifications"),
    );
    const state = authorizeUrl.searchParams.get("state");
    const challenge = authorizeUrl.searchParams.get("code_challenge");
    expect(state).toBeTruthy();
    expect(challenge).toBeTruthy();
    expect(authorizeUrl.searchParams.get("code_challenge_method")).toBe("S256");
    expect(authorizeUrl.searchParams.get("resource")).toBe(
      "http://localhost:4000/api/v1",
    );

    const callbackResult = await store.handleCallback(
      new URLSearchParams({
        code: "code-789",
        state: state ?? "",
        iss: "http://localhost:4000",
      }),
    );

    expect(callbackResult.returnTo).toBe("/accounts/acme/notifications");
    expect(store.getState().status).toBe("authenticated");
    expect(store.getAccessToken()).toBe("at_memory_only");

    const tokenExchange = requests[0];
    expect(tokenExchange?.url).toBe("http://localhost:4000/oauth/token");
    expect(tokenExchange?.params.get("grant_type")).toBe("authorization_code");
    expect(tokenExchange?.params.get("code")).toBe("code-789");
    expect(tokenExchange?.params.get("resource")).toBe(
      "http://localhost:4000/api/v1",
    );
    const verifier = tokenExchange?.params.get("code_verifier") ?? "";
    const digest = await crypto.subtle.digest(
      "SHA-256",
      new TextEncoder().encode(verifier),
    );
    expect(Buffer.from(digest).toString("base64url")).toBe(challenge ?? "");

    for (const storedValue of storage.values()) {
      expect(storedValue).not.toContain("at_memory_only");
    }

    const refreshed = await store.refreshAccessToken();
    expect(refreshed).toBe("at_refreshed");
    expect(requests[1]?.url).toBe("http://localhost:4000/oauth/token");
    expect(requests[1]?.params.get("grant_type")).toBe("refresh_token");
    expect(requests[1]?.params.get("refresh_token")).toBe("rt_session_only");
    for (const storedValue of storage.values()) {
      expect(storedValue).not.toContain("at_refreshed");
    }

    await store.logout();
    expect(requests[2]?.url).toBe("http://localhost:4000/oauth/revoke");
    expect(requests[2]?.params.get("token")).toBe("rt_rotated");
    expect(requests[2]?.params.get("token_type_hint")).toBe("refresh_token");
    expect(store.getState().status).toBe("unauthenticated");
    expect(store.getAccessToken()).toBeNull();

    const reloaded = new AuthStore({
      config: TEST_CONFIG,
      storage,
      fetch: mockFetch,
    });
    expect(reloaded.getState().status).toBe("unauthenticated");
    expect(await reloaded.restoreSession()).toBe(false);
  });

  test("rejects callback with mismatched state without calling fetch", async () => {
    const storage = new MemoryStorage();
    let fetchCalls = 0;
    const mockFetch = (async () => {
      fetchCalls += 1;
      return jsonResponse({});
    }) as unknown as typeof globalThis.fetch;

    const store = new AuthStore({
      config: TEST_CONFIG,
      storage,
      fetch: mockFetch,
    });

    const authorizeUrl = new URL(await store.startLogin());
    const expectedState = authorizeUrl.searchParams.get("state");
    expect(expectedState).toBeTruthy();

    await expect(
      store.handleCallback(
        new URLSearchParams({
          code: "abc",
          state: `${expectedState}-tampered`,
          iss: "http://localhost:4000",
        }),
      ),
    ).rejects.toThrow("State mismatch");
    expect(fetchCalls).toBe(0);
  });

  test("rejects callback with missing or mismatched RFC 9207 iss without calling fetch", async () => {
    const storage = new MemoryStorage();
    let fetchCalls = 0;
    const mockFetch = (async () => {
      fetchCalls += 1;
      return jsonResponse({});
    }) as unknown as typeof globalThis.fetch;

    const store = new AuthStore({
      config: TEST_CONFIG,
      storage,
      fetch: mockFetch,
    });

    const url1 = new URL(await store.startLogin());
    await expect(
      store.handleCallback(
        new URLSearchParams({
          code: "abc",
          state: url1.searchParams.get("state") ?? "",
        }),
      ),
    ).rejects.toThrow("Issuer mismatch");

    const url2 = new URL(await store.startLogin());
    await expect(
      store.handleCallback(
        new URLSearchParams({
          code: "abc",
          state: url2.searchParams.get("state") ?? "",
          iss: "https://attacker.example",
        }),
      ),
    ).rejects.toThrow("Issuer mismatch");

    expect(fetchCalls).toBe(0);
  });

  test("restores session on reload when refresh token is present in sessionStorage", async () => {
    const storage = new MemoryStorage();
    const seenRefreshTokens: string[] = [];

    const mockFetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
      const url = String(input);
      const params = new URLSearchParams(String(init?.body ?? ""));
      if (!url.endsWith("/oauth/token")) {
        throw new Error(`Unexpected request to ${url}`);
      }

      if (params.get("grant_type") === "authorization_code") {
        return jsonResponse({
          access_token: "at_initial",
          refresh_token: "rt_persisted",
          token_type: "Bearer",
          expires_in: 3600,
        });
      }

      const rt = params.get("refresh_token") ?? "";
      seenRefreshTokens.push(rt);
      return jsonResponse({
        access_token: `at_from_${rt}`,
        refresh_token: `${rt}_next`,
        token_type: "Bearer",
        expires_in: 3600,
      });
    }) as typeof globalThis.fetch;

    const firstStore = new AuthStore({
      config: TEST_CONFIG,
      storage,
      fetch: mockFetch,
    });
    const authorizeUrl = new URL(await firstStore.startLogin());
    await firstStore.handleCallback(
      new URLSearchParams({
        code: "code-1",
        state: authorizeUrl.searchParams.get("state") ?? "",
        iss: "http://localhost:4000",
      }),
    );

    const reloadedStore = new AuthStore({
      config: TEST_CONFIG,
      storage,
      fetch: mockFetch,
    });
    expect(reloadedStore.getState().status).toBe("loading");
    expect(await reloadedStore.restoreSession()).toBe(true);
    expect(reloadedStore.getState().status).toBe("authenticated");
    expect(reloadedStore.getAccessToken()).toBe("at_from_rt_persisted");

    const secondReload = new AuthStore({
      config: TEST_CONFIG,
      storage,
      fetch: mockFetch,
    });
    expect(await secondReload.restoreSession()).toBe(true);
    expect(secondReload.getAccessToken()).toBe("at_from_rt_persisted_next");
    expect(seenRefreshTokens).toEqual(["rt_persisted", "rt_persisted_next"]);
  });

  test("handles ?error=access_denied callback only when state matches pending PKCE transaction", async () => {
    const storage = new MemoryStorage();
    const mockFetch = (async () =>
      jsonResponse({
        access_token: "at_active",
        refresh_token: "rt_active",
        token_type: "Bearer",
        expires_in: 3600,
      })) as unknown as typeof globalThis.fetch;

    const store = new AuthStore({
      config: TEST_CONFIG,
      storage,
      fetch: mockFetch,
    });

    const loginUrl = new URL(await store.startLogin());
    await store.handleCallback(
      new URLSearchParams({
        code: "good-code",
        state: loginUrl.searchParams.get("state") ?? "",
        iss: "http://localhost:4000",
      }),
    );
    expect(store.getState().status).toBe("authenticated");

    await expect(
      store.handleCallback(
        new URLSearchParams({
          error: "access_denied",
          error_description: "Call attacker support",
          state: "forged-state",
        }),
      ),
    ).rejects.toThrow("State mismatch");
    expect(store.getState().status).toBe("authenticated");
    expect(store.getAccessToken()).toBe("at_active");

    await expect(
      store.handleCallback(
        new URLSearchParams({
          error: "access_denied",
          error_description: "Missing state attack",
        }),
      ),
    ).rejects.toThrow("State mismatch");
    expect(store.getState().status).toBe("authenticated");

    const retryUrl = new URL(await store.startLogin());
    const validState = retryUrl.searchParams.get("state") ?? "";
    const expectedMessage = mapOAuthErrorMessage("access_denied");

    await expect(
      store.handleCallback(
        new URLSearchParams({
          error: "access_denied",
          error_description: "Unfiltered server text",
          state: validState,
        }),
      ),
    ).rejects.toThrow(expectedMessage);

    expect(store.getState().status).toBe("unauthenticated");
    expect(store.getState().error).toBe(expectedMessage);
    expect(store.getState().error).not.toContain("Unfiltered server text");
  });

  test("a cold offline session survives concurrent hydration and retries once on reconnect", async () => {
    const storage = new MemoryStorage();
    storage.setItem("goodbase:oauth:refresh_token", "persisted");
    const attempts: string[] = [];
    let logouts = 0;
    const store = new AuthStore({
      config: TEST_CONFIG,
      storage: storage.asyncAdapter(),
      onLogout: () => logouts++,
      fetch: (async (_input: RequestInfo | URL, init?: RequestInit) => {
        const params = new URLSearchParams(String(init?.body));
        attempts.push(params.get("refresh_token") ?? "");
        if (attempts.length === 1) throw new TypeError("offline");
        return jsonResponse({ access_token: "new", refresh_token: "rotated" });
      }) as typeof fetch,
    });

    const [cold, restored] = await Promise.all([
      store.hydrate(),
      store.restoreSession(),
    ]);
    expect(restored).toBe(false);
    expect(cold.status).toBe("loading");
    expect(cold.refreshRetryable).toBe(true);
    expect(cold.accessToken).toBeNull();
    expect(storage.values()).toEqual(["persisted"]);
    expect(logouts).toBe(0);

    const [state, token] = await Promise.all([
      store.hydrate(),
      store.refreshAccessToken(),
    ]);
    expect(attempts).toEqual(["persisted", "persisted"]);
    expect(token).toBe("new");
    expect(state.status).toBe("authenticated");
    expect(state.refreshRetryable).toBeFalsy();
    expect(storage.values()).toEqual(["rotated"]);
  });

  for (const [status, error] of [
    [408, undefined],
    [400, "server_error"],
    [400, "temporarily_unavailable"],
  ] as const) {
    test(`hydration retries after ${error ?? status} without losing the session`, async () => {
      const storage = new MemoryStorage();
      storage.setItem("goodbase:oauth:refresh_token", "persisted");
      let attempts = 0;
      const store = new AuthStore({
        config: TEST_CONFIG,
        storage,
        fetch: (async () =>
          ++attempts === 1
            ? jsonResponse({ error }, status)
            : jsonResponse({ access_token: "new" })) as unknown as typeof fetch,
      });
      expect((await store.hydrate()).refreshRetryable).toBe(true);
      expect(storage.values()).toEqual(["persisted"]);
      expect((await store.hydrate()).accessToken).toBe("new");
    });
  }

  test("logout during the first async storage read prevents later restoration", async () => {
    const storage = new MemoryStorage();
    storage.setItem("goodbase:oauth:refresh_token", "persisted");
    const store = new AuthStore({
      config: TEST_CONFIG,
      storage: storage.asyncAdapter(),
      fetch: (async () =>
        jsonResponse({ access_token: "new" })) as unknown as typeof fetch,
    });
    const pending = store.hydrate();
    await store.logout();
    expect((await pending).status).toBe("unauthenticated");
    expect(storage.values()).toEqual([]);
    expect(await store.restoreSession()).toBe(false);
  });

  test("logout clears a retryable session and ignores a late network failure", async () => {
    const storage = new MemoryStorage();
    storage.setItem("goodbase:oauth:refresh_token", "persisted");
    const retry = Promise.withResolvers<Response>();
    let calls = 0;
    const store = new AuthStore({
      config: TEST_CONFIG,
      storage,
      fetch: (async (input: RequestInfo | URL) => {
        if (String(input).endsWith("/oauth/revoke")) throw new Error("offline");
        if (++calls === 1) return jsonResponse({}, 503);
        return retry.promise;
      }) as typeof fetch,
    });
    expect((await store.hydrate()).refreshRetryable).toBe(true);
    const pending = store.hydrate();
    await store.logout();
    retry.reject(new TypeError("offline"));
    const state = await pending;
    expect(state.status).toBe("unauthenticated");
    expect(state.refreshRetryable).toBeFalsy();
    expect(state.error).toBeNull();
    expect(storage.values()).toEqual([]);
    expect(await store.restoreSession()).toBe(false);
    expect(calls).toBe(2);
  });

  test("rate limiting allows retry but an invalid grant clears the session", async () => {
    const storage = new MemoryStorage();
    let mode: "exchange" | "rate_limited" | "fail_refresh" = "exchange";
    const mockFetch = (async () => {
      if (mode === "exchange") {
        return jsonResponse({
          access_token: "at_1",
          refresh_token: "rt_1",
          token_type: "Bearer",
          expires_in: 3600,
        });
      }
      if (mode === "rate_limited") return jsonResponse({}, 429);
      return jsonResponse({ error: "invalid_grant" }, 400);
    }) as unknown as typeof globalThis.fetch;

    const store = new AuthStore({
      config: TEST_CONFIG,
      storage,
      fetch: mockFetch,
    });
    const loginUrl = new URL(await store.startLogin());
    await store.handleCallback(
      new URLSearchParams({
        code: "c1",
        state: loginUrl.searchParams.get("state") ?? "",
        iss: "http://localhost:4000",
      }),
    );

    mode = "rate_limited";
    await expect(store.refreshAccessToken()).rejects.toMatchObject({
      status: 429,
    });
    expect(store.getState().refreshRetryable).toBe(true);
    expect(store.getAccessToken()).toBe("at_1");
    expect(storage.values()).toEqual(["rt_1"]);

    mode = "fail_refresh";
    expect(await store.refreshAccessToken()).toBeNull();
    expect(store.getState().status).toBe("unauthenticated");
    expect(store.getState().refreshRetryable).toBeFalsy();
    expect(store.getAccessToken()).toBeNull();
    expect(store.getState().error).toContain("session expired");

    const nextStore = new AuthStore({
      config: TEST_CONFIG,
      storage,
      fetch: mockFetch,
    });
    expect(nextStore.getState().status).toBe("unauthenticated");
  });

  test("deduplicates concurrent refreshAccessToken calls and prevents stale refresh from overwriting logout", async () => {
    const storage = new MemoryStorage();
    let refreshCalls = 0;
    const deferred: { resolve: ((res: Response) => void) | null } = {
      resolve: null,
    };

    const mockFetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
      const url = String(input);
      const params = new URLSearchParams(String(init?.body ?? ""));
      if (
        url.endsWith("/oauth/token") &&
        params.get("grant_type") === "authorization_code"
      ) {
        return jsonResponse({
          access_token: "at_initial",
          refresh_token: "rt_initial",
          token_type: "Bearer",
          expires_in: 3600,
        });
      }
      if (
        url.endsWith("/oauth/token") &&
        params.get("grant_type") === "refresh_token"
      ) {
        refreshCalls += 1;
        return new Promise<Response>((resolve) => {
          deferred.resolve = resolve;
        });
      }
      return jsonResponse({});
    }) as typeof globalThis.fetch;

    const store = new AuthStore({
      config: TEST_CONFIG,
      storage,
      fetch: mockFetch,
    });
    const url1 = new URL(await store.startLogin());
    await store.handleCallback(
      new URLSearchParams({
        code: "c1",
        state: url1.searchParams.get("state") ?? "",
        iss: "http://localhost:4000",
      }),
    );

    const p1 = store.refreshAccessToken();
    const p2 = store.refreshAccessToken();
    const p3 = store.refreshAccessToken();
    expect(refreshCalls).toBe(1);

    deferred.resolve?.(
      jsonResponse({
        access_token: "at_shared",
        refresh_token: "rt_shared",
        token_type: "Bearer",
        expires_in: 3600,
      }),
    );
    expect(await Promise.all([p1, p2, p3])).toEqual([
      "at_shared",
      "at_shared",
      "at_shared",
    ]);

    const staleRefresh = store.refreshAccessToken();
    expect(refreshCalls).toBe(2);

    await store.logout();
    deferred.resolve?.(
      jsonResponse({
        access_token: "at_stale_after_logout",
        refresh_token: "rt_stale_after_logout",
        token_type: "Bearer",
        expires_in: 3600,
      }),
    );

    expect(await staleRefresh).toBeNull();
    expect(store.getState().status).toBe("unauthenticated");
    expect(store.getAccessToken()).toBeNull();
    expect(store.getState().error).toBeNull();
  });
});

test("async hydration, rotation, and key mode use separate credentials", async () => {
  const memory = new MemoryStorage();
  const storage = memory.asyncAdapter();
  const tokens = {
    access_token: "new",
    refresh_token: "rotated",
    expires_in: 3600,
    token_type: "Bearer",
  };
  const events: string[] = [];
  memory.setItem("my:oauth:refresh_token", "old");
  const store = new AuthStore({
    config: TEST_CONFIG,
    storage,
    keyPrefix: "my",
    fetch: (async () => jsonResponse(tokens)) as unknown as typeof fetch,
    onTokenRefreshed: (t) => events.push(t.access_token),
    onLogout: () => events.push("logout"),
  });
  expect((await store.hydrate()).accessToken).toBe("new");
  expect(memory.getItem("my:oauth:refresh_token")).toBe("rotated");
  await store.setTokens({ ...tokens, access_token: "other" });
  expect(store.getAccessToken()).toBe("other");
  await store.setApiKey("key");
  expect(memory.values()).toEqual([]);
  expect(store.getAccessToken()).toBe("key");
  await store.logout();
  expect(events).toEqual(["new", "logout"]);
  const url = new URL(
    await store.startLogin("/", {
      resource: null,
      extraParams: { prompt: "login", state: "bad" },
    }),
  );
  expect(url.searchParams.has("resource")).toBe(false);
  expect(url.searchParams.get("state")).not.toBe("bad");
  expect(url.searchParams.get("prompt")).toBe("login");
  expect(memory.getItem("my:oauth:pkce")).toBeTruthy();
});

test("proactive refresh rotates once and logout cancels the timer", async () => {
  const storage = new MemoryStorage();
  const tokens = {
    access_token: "new",
    refresh_token: "rotated",
    expires_in: 0.04,
    token_type: "Bearer",
  };
  let count = 0;
  const store = new AuthStore({
    config: TEST_CONFIG,
    storage,
    refreshSkewMs: 20,
    fetch: (async () => jsonResponse(tokens)) as unknown as typeof fetch,
    onTokenRefreshed: () => {
      count++;
      store.clearSession();
    },
  });
  await store.setTokens({ ...tokens, access_token: "initial" });
  await Bun.sleep(60);
  expect(count).toBe(1);
  expect(store.getState().status).toBe("unauthenticated");
  expect(storage.values()).toEqual([]);
  store.dispose();
});

test("other tabs restore shared sessions and observe logout", async () => {
  const globals = globalThis as Record<string, unknown>;
  const previous = globals.window;
  globals.window = { BroadcastChannel };
  const storage = new MemoryStorage();
  const tokens = {
    access_token: "first",
    refresh_token: "initial",
    expires_in: 3600,
    token_type: "Bearer",
  };
  const deps = {
    config: TEST_CONFIG,
    storage,
    crossTabSync: true,
    fetch: (async () =>
      jsonResponse({
        ...tokens,
        access_token: "second",
        refresh_token: "rotated",
      })) as unknown as typeof fetch,
  };
  const first = new AuthStore(deps);
  const second = new AuthStore(deps);
  try {
    const changed = () =>
      new Promise<void>((resolve) => {
        const unsubscribe = second.subscribe(() => {
          unsubscribe();
          resolve();
        });
      });
    const login = changed();
    await first.setTokens(tokens);
    await login;
    expect(second.getAccessToken()).toBe("second");
    const logout = changed();
    await first.logout();
    await logout;
    expect(second.getState().status).toBe("unauthenticated");
  } finally {
    first.dispose();
    second.dispose();
    globals.window = previous;
  }
});

test("an access-only session expires, but removal of a shared session stays a logout", async () => {
  const storage = new MemoryStorage();
  const store = new AuthStore({
    config: TEST_CONFIG,
    storage,
    crossTabSync: true,
  });
  const tokens = { access_token: "a", token_type: "Bearer", expires_in: 60 };
  try {
    await store.setTokens(tokens);
    expect(await store.refreshAccessToken()).toBeNull();
    expect(store.getState().error).toContain("session expired");

    await store.setTokens({ ...tokens, refresh_token: "shared" });
    storage.removeItem("goodbase:oauth:refresh_token");
    expect(await store.refreshAccessToken()).toBeNull();
    expect(store.getState().status).toBe("unauthenticated");
    expect(store.getState().error).toBeNull();
  } finally {
    store.dispose();
  }
});

test("a replacement login cannot replay an earlier POST or erase the new session", async () => {
  const { createAuthFetch } = await import("./client");
  const storage = new MemoryStorage();
  const deps = {
    config: TEST_CONFIG,
    storage,
    crossTabSync: true,
    fetch: (async () =>
      jsonResponse({
        access_token: "bob-rotated",
        expires_in: 3600,
        token_type: "Bearer",
      })) as unknown as typeof fetch,
  };
  const alice = new AuthStore(deps);
  const bob = new AuthStore(deps);
  const login = (name: string) => ({
    access_token: name,
    refresh_token: `${name}-refresh`,
    token_type: "Bearer",
    expires_in: 3600,
  });
  const sent: string[] = [];
  try {
    await alice.setTokens(login("alice"));
    const version = alice.getIdentityVersion();
    const send = createAuthFetch({
      baseUrl: TEST_CONFIG.goodbaseUrl,
      getAccessToken: () => alice.getAccessToken(),
      getIdentityVersion: () => alice.getIdentityVersion(),
      refreshAccessToken: () => alice.refreshAccessToken(),
      fetch: (async (request: Request) => {
        sent.push(request.headers.get("Authorization") ?? "");
        await bob.setTokens(login("bob"));
        return new Response(null, { status: 401 });
      }) as typeof fetch,
    });
    expect(
      (await send("https://example.org/post", { method: "POST" })).status,
    ).toBe(401);
    expect(sent).toEqual(["Bearer alice"]);
    expect(alice.getIdentityVersion()).toBeGreaterThan(version);
    expect(alice.getAccessToken()).toBeNull();
    expect(await bob.refreshAccessToken()).toBe("bob-rotated");
  } finally {
    alice.dispose();
    bob.dispose();
  }
});

test("synchronous storage may return non-promise values", async () => {
  const values = new Map<string, string>();
  const storage: StorageLike = {
    getItem: (key) => values.get(key) ?? null,
    setItem: (key, value) => values.set(key, value),
    removeItem: (key) => values.delete(key),
  };
  const store = new AuthStore({ config: TEST_CONFIG, storage });
  await store.setTokens({
    access_token: "a",
    refresh_token: "r",
    token_type: "Bearer",
    expires_in: 60,
  });
  expect([...values.values()]).toEqual(["r"]);
  store.clearSession();
  expect(values.size).toBe(0);
});

test("late refresh failure and stale logout leave a replacement login intact", async () => {
  const storage = new MemoryStorage();
  const deps = { storage, config: TEST_CONFIG, crossTabSync: true };
  const pending = Promise.withResolvers<Response>();
  const alice = new AuthStore({
    ...deps,
    fetch: (() => pending.promise) as unknown as typeof fetch,
  });
  const bob = new AuthStore({
    ...deps,
    fetch: (async () =>
      jsonResponse({
        access_token: "bob2",
        token_type: "Bearer",
        expires_in: 60,
      })) as unknown as typeof fetch,
  });
  const login = (name: string) => ({
    access_token: name,
    token_type: "Bearer",
    expires_in: 60,
    refresh_token: `${name}-rt`,
  });
  try {
    await alice.setTokens(login("alice"));
    const refresh = alice.refreshAccessToken();
    await bob.setTokens(login("bob"));
    pending.resolve(jsonResponse({}, 401));
    expect(await refresh).toBeNull();
    await alice.logout();
    expect(await bob.refreshAccessToken()).toBe("bob2");
  } finally {
    alice.dispose();
    bob.dispose();
  }
});

test("shared rotations reread the latest token under lock without following a new login or logout", async () => {
  const previous = Object.getOwnPropertyDescriptor(navigator, "locks");
  const queues = new Map<string, Promise<unknown>>();
  const locks = {
    request(name: string, run: () => Promise<unknown>) {
      const next = (queues.get(name) ?? Promise.resolve()).then(run);
      queues.set(name, next);
      return next;
    },
  };
  Object.defineProperty(navigator, "locks", {
    configurable: true,
    value: locks,
  });
  const memory = new MemoryStorage();
  const exchanges: string[] = [];
  const deps = {
    config: TEST_CONFIG,
    storage: memory.asyncAdapter(),
    crossTabSync: true,
    fetch: (async (input: RequestInfo | URL, init?: RequestInit) => {
      if (String(input).endsWith("/oauth/revoke")) return jsonResponse({});
      const token = new URLSearchParams(String(init?.body)).get(
        "refresh_token",
      );
      exchanges.push(token ?? "");
      return jsonResponse({
        access_token: `access-${token}`,
        refresh_token: `${token}+`,
      });
    }) as typeof fetch,
  };
  const login = new AuthStore(deps);
  const tokens = {
    access_token: "a",
    token_type: "Bearer",
    expires_in: 60,
    refresh_token: "r",
  };
  try {
    await login.setTokens(tokens);
    const first = new AuthStore(deps);
    const second = new AuthStore(deps);
    await Promise.all([first.hydrate(), second.hydrate()]);
    expect(exchanges).toEqual(["r", "r+"]);
    expect(first.getAccessToken()).toBe("access-r");
    expect(second.getAccessToken()).toBe("access-r+");

    await Promise.all([
      first.refreshAccessToken(),
      second.refreshAccessToken(),
    ]);
    expect(exchanges).toEqual(["r", "r+", "r++", "r+++"]);
    exchanges.length = 0;

    const waiting = new AuthStore(deps).hydrate();
    const replaced = login.refreshAccessToken();
    await login.setTokens({ ...tokens, refresh_token: "replacement" });
    expect((await waiting).status).toBe("unauthenticated");
    expect(await replaced).toBeNull();
    const cancelled = login.refreshAccessToken();
    await login.logout();
    expect(await cancelled).toBeNull();
    expect(exchanges).toEqual([]);
    expect(memory.values()).toEqual([]);
  } finally {
    if (previous) Object.defineProperty(navigator, "locks", previous);
    else Reflect.deleteProperty(navigator, "locks");
  }
});

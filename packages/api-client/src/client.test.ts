import { describe, expect, test } from "bun:test";
import { QueryClient } from "@tanstack/react-query";
import spec from "../openapi.json";
import { AuthStore } from "./auth_store";
import {
  ACCOUNT_HEADER,
  accountHeaders,
  configureGoodBaseClient,
  createAuthFetch,
  createGoodBaseClient,
} from "./client";
import { ApiError } from "./errors";
import * as generated from "./generated/@tanstack/react-query.gen";
import {
  goodBaseWebApiV1AccountControllerIndex,
  goodBaseWebApiV1AccountSettingsControllerUpdate,
  goodBaseWebApiV1FileControllerIndex,
  goodBaseWebApiV1MeControllerShow,
  goodBaseWebApiV1MeControllerShowQueryKey,
  goodBaseWebApiV1SocketTokenControllerCreate,
  registerPushDevice,
  unregisterPushDevice,
} from "./index";

describe("Goodbase Hey API client & authFetch", () => {
  test("generated ranked mutations override retry and offline queue defaults", () => {
    const client = new QueryClient({
      defaultOptions: { mutations: { retry: 2, networkMode: "online" } },
    });
    const exports: Record<string, unknown> = generated;
    for (const action of ["Retrieve", "Similar"]) {
      if (!(`/api/v1/search/${action.toLowerCase()}` in spec.paths)) continue;
      const name = `goodBaseSearchWebApiSearchController${action}Mutation`;
      const factory = exports[name];
      if (typeof factory !== "function") throw new Error(`Missing ${name}`);
      const options = client.defaultMutationOptions(factory());
      expect(options.retry).toBe(false);
      expect(options.networkMode).toBe("always");
    }
  });

  test("a successful refresh never resubmits explicit actions, but retries ordinary search", async () => {
    for (const operation of [
      "search/retrieve",
      "search/similar",
      "plugins/acme.loyalty/actions/adjust",
      "search/suggest",
    ]) {
      let posts = 0;
      let refreshes = 0;
      const auth = createAuthFetch({
        baseUrl: "https://example.org",
        getAccessToken: () => "old",
        refreshAccessToken: async () => {
          refreshes++;
          return "fresh";
        },
        fetch: (async () =>
          new Response(null, {
            status: ++posts === 1 ? 401 : 200,
          })) as unknown as typeof fetch,
      });
      const response = await auth(
        `https://example.org/api/v1/${operation}?a=1`,
        { method: "POST", body: "{}" },
      );
      expect(refreshes).toBe(1);
      expect(posts).toBe(operation === "search/suggest" ? 2 : 1);
      expect(response.status).toBe(operation === "search/suggest" ? 200 : 401);
    }
  });

  test("attaches Bearer token and X-Goodbase-Account only on account-scoped paths", async () => {
    const seen: Array<{
      url: string;
      auth: string | null;
      account: string | null;
    }> = [];

    const mockFetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
      const request =
        input instanceof Request ? input : new Request(input, init);
      seen.push({
        url: new URL(request.url).pathname,
        auth: request.headers.get("authorization"),
        account: request.headers.get(ACCOUNT_HEADER),
      });
      return new Response(JSON.stringify({ data: {} }), {
        status: 200,
        headers: { "Content-Type": "application/json" },
      });
    }) as typeof globalThis.fetch;

    const client = createGoodBaseClient({
      baseUrl: "http://localhost:4000",
      getAccessToken: () => "tok_abc",
      getAccountSlug: () => "acme",
      fetch: mockFetch,
    });

    await goodBaseWebApiV1MeControllerShow({ client });
    await goodBaseWebApiV1AccountControllerIndex({ client });
    await goodBaseWebApiV1SocketTokenControllerCreate({ client });

    expect(seen).toEqual([
      { url: "/api/v1/me", auth: "Bearer tok_abc", account: "acme" },
      { url: "/api/v1/accounts", auth: "Bearer tok_abc", account: null },
      { url: "/api/v1/socket_token", auth: "Bearer tok_abc", account: null },
    ]);
  });

  test.each(["", "/gateway"])(
    "direct SDK scopes push devices by method and path under '%s'",
    async (prefix) => {
      const seen: Request[] = [];
      const client = createGoodBaseClient({
        baseUrl: `https://example.test${prefix}/`,
        getAccessToken: () => "token",
        getAccountSlug: () => "acme",
        userScopedPaths: ["/api/v1/profile/*"],
        fetch: (async (request: Request) => {
          seen.push(request);
          return new Response(null, { status: 204 });
        }) as typeof fetch,
      });
      const path = { installation_id: "device-1" };
      const device = "/api/v1/me/push-devices/device-1";
      await registerPushDevice({ client, path, body: { token: "abcd" } });
      await unregisterPushDevice({ client, path });
      await goodBaseWebApiV1MeControllerShow({ client });
      await client.get({ url: device });
      await client.delete({ url: `${device}/history` });
      await client.delete({ url: `${device}/?trace=1` });
      await client.get({ url: "/api/v1/profile/details" });
      await client.get({ url: "/api/v1/openapi" });
      expect(
        seen.every(
          (req) => req.headers.get("authorization") === "Bearer token",
        ),
      ).toBe(true);
      expect(
        seen.map((req) => [
          req.method,
          new URL(req.url).pathname,
          req.headers.get(ACCOUNT_HEADER),
        ]),
      ).toEqual([
        ["PUT", `${prefix}${device}`, null],
        ["DELETE", `${prefix}${device}`, null],
        ["GET", `${prefix}/api/v1/me`, "acme"],
        ["GET", `${prefix}${device}`, "acme"],
        ["DELETE", `${prefix}${device}/history`, "acme"],
        ["DELETE", `${prefix}${device}/`, null],
        ["GET", `${prefix}/api/v1/profile/details`, null],
        ["GET", `${prefix}/api/v1/openapi`, null],
      ]);
    },
  );

  test("a service account key works without naming an account, while an admin key still names one", async () => {
    const store = new AuthStore({
      config: {
        goodbaseUrl: "http://localhost:4000",
        oauthClientId: "client",
        oauthScopes: "api:read",
        redirectUri: "http://localhost:3000/callback",
      },
      storage: null,
    });
    const seen: Array<[string, string | null]> = [];
    const client = createGoodBaseClient({
      baseUrl: "http://localhost:4000",
      getAccessToken: () => store.getAccessToken(),
      isServiceAccountKey: () => store.isServiceAccountKey(),
      getAccountSlug: () => "acme",
      fetch: (async (request: Request) => {
        const account = request.headers.get(ACCOUNT_HEADER);
        const token = request.headers.get("authorization");
        seen.push([new URL(request.url).pathname, account]);
        // The API refuses the header from a service account and needs it from an admin key.
        return token === "Bearer service" && account
          ? Response.json(
              { errors: { detail: "Header not allowed" } },
              { status: 400 },
            )
          : Response.json({ data: [], next_after: null });
      }) as typeof fetch,
    });
    const calls = async () => {
      await goodBaseWebApiV1MeControllerShow({ client, throwOnError: true });
      await goodBaseWebApiV1FileControllerIndex({
        client,
        headers: accountHeaders("acme"),
        throwOnError: true,
      });
    };
    await store.setApiKey("service");
    await calls();
    await store.setApiKey("admin", "admin");
    await calls();
    expect(seen).toEqual([
      ["/api/v1/me", null],
      ["/api/v1/files", null],
      ["/api/v1/me", "acme"],
      ["/api/v1/files", "acme"],
    ]);
  });

  test("supports custom userScopedPaths and isAccountScopedPath overrides", async () => {
    const seenAccounts: Array<string | null> = [];
    const mockFetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
      const request =
        input instanceof Request ? input : new Request(input, init);
      seenAccounts.push(request.headers.get(ACCOUNT_HEADER));
      return new Response(JSON.stringify({ data: {} }), {
        status: 200,
        headers: { "Content-Type": "application/json" },
      });
    }) as typeof globalThis.fetch;

    const clientWithExtraPaths = createGoodBaseClient({
      baseUrl: "http://localhost:4000",
      getAccessToken: () => "tok_abc",
      getAccountSlug: () => "acme",
      userScopedPaths: ["/api/v1/me"],
      fetch: mockFetch,
    });
    await goodBaseWebApiV1MeControllerShow({ client: clientWithExtraPaths });

    const clientWithPredicate = createGoodBaseClient({
      baseUrl: "http://localhost:4000",
      getAccessToken: () => "tok_abc",
      getAccountSlug: () => "acme",
      isAccountScopedPath: (pathname) => pathname === "/api/v1/accounts",
      fetch: mockFetch,
    });
    await goodBaseWebApiV1MeControllerShow({ client: clientWithPredicate });
    await goodBaseWebApiV1AccountControllerIndex({
      client: clientWithPredicate,
    });

    expect(seenAccounts).toEqual([null, null, "acme"]);
  });

  test("explicit per-call account header overrides default and isolates React Query keys", async () => {
    const outboundAccountHeaders: Array<string | null> = [];
    const mockFetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
      const request =
        input instanceof Request ? input : new Request(input, init);
      outboundAccountHeaders.push(request.headers.get(ACCOUNT_HEADER));
      return new Response(JSON.stringify({ data: {} }), {
        status: 200,
        headers: { "Content-Type": "application/json" },
      });
    }) as typeof globalThis.fetch;

    const client = createGoodBaseClient({
      baseUrl: "http://localhost:4000",
      getAccessToken: () => "tok_abc",
      getAccountSlug: () => "default",
      fetch: mockFetch,
    });

    await goodBaseWebApiV1MeControllerShow({
      client,
      headers: accountHeaders("override"),
    });
    expect(outboundAccountHeaders).toEqual(["override"]);

    const keyA = goodBaseWebApiV1MeControllerShowQueryKey({
      headers: accountHeaders("alpha"),
    });
    const keyB = goodBaseWebApiV1MeControllerShowQueryKey({
      headers: accountHeaders("beta"),
    });

    expect(keyA).not.toEqual(keyB);
    expect(keyA[0].headers).toEqual({ [ACCOUNT_HEADER]: "alpha" });
    expect(keyB[0].headers).toEqual({ [ACCOUNT_HEADER]: "beta" });
  });

  test("single-flight 401 refresh lock refreshes once for concurrent requests and retries", async () => {
    let currentToken = "expired_token";
    let refreshCalls = 0;

    const mockFetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
      const request =
        input instanceof Request ? input : new Request(input, init);
      if (request.headers.get("authorization") === "Bearer expired_token") {
        return new Response(
          JSON.stringify({ errors: { detail: "Unauthorized" } }),
          { status: 401, headers: { "Content-Type": "application/json" } },
        );
      }
      return new Response(
        JSON.stringify({
          data: {
            ok: true,
            auth: request.headers.get("authorization"),
          },
        }),
        { status: 200, headers: { "Content-Type": "application/json" } },
      );
    }) as typeof globalThis.fetch;

    const client = createGoodBaseClient({
      baseUrl: "http://localhost:4000",
      getAccessToken: () => currentToken,
      getAccountSlug: () => "acme",
      refreshAccessToken: async () => {
        refreshCalls += 1;
        await Bun.sleep(15);
        currentToken = "fresh_token";
        return currentToken;
      },
      fetch: mockFetch,
    });

    const [res1, res2, res3] = await Promise.all([
      goodBaseWebApiV1MeControllerShow({ client }),
      goodBaseWebApiV1MeControllerShow({ client }),
      goodBaseWebApiV1MeControllerShow({ client }),
    ]);

    expect(refreshCalls).toBe(1);
    expect(res1.response?.status).toBe(200);
    expect(res2.response?.status).toBe(200);
    expect(res3.response?.status).toBe(200);
  });

  test("PATCH 401 retry preserves JSON body and attaches refreshed Authorization header", async () => {
    let currentToken = "expired_token";
    const attempts: Array<{
      method: string;
      auth: string | null;
      body: string;
    }> = [];

    const mockFetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
      const request =
        input instanceof Request ? input : new Request(input, init);
      const bodyText = await request.text();
      attempts.push({
        method: request.method,
        auth: request.headers.get("authorization"),
        body: bodyText,
      });

      if (request.headers.get("authorization") === "Bearer expired_token") {
        return new Response(
          JSON.stringify({ errors: { detail: "Unauthorized" } }),
          { status: 401, headers: { "Content-Type": "application/json" } },
        );
      }

      return new Response(
        JSON.stringify({ data: { time_zone: "America/Chicago" } }),
        { status: 200, headers: { "Content-Type": "application/json" } },
      );
    }) as typeof globalThis.fetch;

    const client = createGoodBaseClient({
      baseUrl: "http://localhost:4000",
      getAccessToken: () => currentToken,
      getAccountSlug: () => "acme",
      refreshAccessToken: async () => {
        currentToken = "fresh_token";
        return currentToken;
      },
      fetch: mockFetch,
    });

    const res = await goodBaseWebApiV1AccountSettingsControllerUpdate({
      client,
      headers: accountHeaders("acme"),
      body: { time_zone: "America/Chicago" },
    });

    expect(res.response?.status).toBe(200);
    expect(attempts).toEqual([
      {
        method: "PATCH",
        auth: "Bearer expired_token",
        body: JSON.stringify({ time_zone: "America/Chicago" }),
      },
      {
        method: "PATCH",
        auth: "Bearer fresh_token",
        body: JSON.stringify({ time_zone: "America/Chicago" }),
      },
    ]);
  });

  test("post-logout 401 does not refresh or trigger onAuthExpired", async () => {
    let currentToken: string | null = "active_token";
    let refreshCalls = 0;
    let expiredCalls = 0;

    const mockFetch = (async () => {
      currentToken = null;
      return new Response(
        JSON.stringify({ errors: { detail: "Unauthorized" } }),
        { status: 401, headers: { "Content-Type": "application/json" } },
      );
    }) as unknown as typeof globalThis.fetch;

    const client = createGoodBaseClient({
      baseUrl: "http://localhost:4000",
      getAccessToken: () => currentToken,
      refreshAccessToken: async () => {
        refreshCalls += 1;
        return "should_not_happen";
      },
      onAuthExpired: () => {
        expiredCalls += 1;
      },
      fetch: mockFetch,
    });

    const res = await goodBaseWebApiV1AccountControllerIndex({ client });
    expect(res.response?.status).toBe(401);
    expect(refreshCalls).toBe(0);
    expect(expiredCalls).toBe(0);
  });

  test("staggered 401 retries immediately with newer token without re-refreshing", async () => {
    let currentToken = "old_token";
    let refreshCalls = 0;
    const seenAuthHeaders: Array<string | null> = [];

    const mockFetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
      const request =
        input instanceof Request ? input : new Request(input, init);
      const auth = request.headers.get("authorization");
      seenAuthHeaders.push(auth);
      if (auth === "Bearer old_token") {
        currentToken = "already_rotated_token";
        return new Response(
          JSON.stringify({ errors: { detail: "Unauthorized" } }),
          { status: 401, headers: { "Content-Type": "application/json" } },
        );
      }
      return new Response(JSON.stringify({ data: [] }), {
        status: 200,
        headers: { "Content-Type": "application/json" },
      });
    }) as typeof globalThis.fetch;

    const client = createGoodBaseClient({
      baseUrl: "http://localhost:4000",
      getAccessToken: () => currentToken,
      refreshAccessToken: async () => {
        refreshCalls += 1;
        return "second_rotation";
      },
      fetch: mockFetch,
    });

    const res = await goodBaseWebApiV1AccountControllerIndex({ client });
    expect(res.response?.status).toBe(200);
    expect(refreshCalls).toBe(0);
    expect(seenAuthHeaders).toEqual([
      "Bearer old_token",
      "Bearer already_rotated_token",
    ]);
  });

  test("a thrown network error during 401 refresh returns the 401 without expiring or replaying", async () => {
    let attempts = 0;
    let expired = 0;
    let requests = 0;
    const request = createAuthFetch({
      baseUrl: "https://example.org",
      getAccessToken: () => "old",
      refreshAccessToken: async () => {
        if (++attempts === 1) throw new TypeError("offline");
        return "fresh";
      },
      onAuthExpired: () => expired++,
      fetch: (async (input: Request) => {
        requests++;
        return new Response(null, {
          status:
            input.headers.get("authorization") === "Bearer fresh" ? 200 : 401,
        });
      }) as typeof fetch,
    });
    const url = "https://example.org/api/v1/widgets";
    const results = await Promise.all([request(url), request(url)]);
    expect(results.map(({ status }) => status)).toEqual([401, 401]);
    expect(requests).toBe(2);
    expect(attempts).toBe(1);
    expect(expired).toBe(0);
    expect((await request(url)).status).toBe(200);
    expect(requests).toBe(4);
    expect(attempts).toBe(2);
  });

  test("invokes onAuthExpired once when refresh fails", async () => {
    let expiredCalls = 0;

    const mockFetch = (async () =>
      new Response(JSON.stringify({ errors: { detail: "Unauthorized" } }), {
        status: 401,
        headers: { "Content-Type": "application/json" },
      })) as unknown as typeof globalThis.fetch;

    const client = createGoodBaseClient({
      baseUrl: "http://localhost:4000",
      getAccessToken: () => "expired_token",
      refreshAccessToken: async () => null,
      onAuthExpired: () => {
        expiredCalls += 1;
      },
      fetch: mockFetch,
    });

    const [res1, res2] = await Promise.all([
      goodBaseWebApiV1AccountControllerIndex({ client }),
      goodBaseWebApiV1AccountControllerIndex({ client }),
    ]);

    expect(expiredCalls).toBe(1);
    expect(res1.response?.status).toBe(401);
    expect(res2.response?.status).toBe(401);
  });

  test.each([
    ["network failure", new TypeError("offline")],
    ["cancellation", new DOMException("cancelled", "AbortError")],
  ])("a %s keeps its original error", async (_name, failure) => {
    const client = createGoodBaseClient({
      baseUrl: "http://localhost:4000",
      getAccessToken: () => "tok_abc",
      fetch: (async () => {
        throw failure;
      }) as unknown as typeof fetch,
    });

    const result = await goodBaseWebApiV1MeControllerShow({ client });
    expect(result.error as unknown).toBe(failure);
    expect(result.response).toBeUndefined();
    const thrown = await goodBaseWebApiV1MeControllerShow({
      client,
      throwOnError: true,
    }).catch((error: unknown) => error);
    expect(thrown).toBe(failure);
  });

  test("error interceptor normalizes thrown SDK errors into ApiError with status and does not stack", async () => {
    const mockFetch = (async () =>
      new Response(JSON.stringify({ errors: { detail: "Forbidden" } }), {
        status: 403,
        headers: { "Content-Type": "application/json" },
      })) as unknown as typeof globalThis.fetch;

    const isolated = createGoodBaseClient({
      baseUrl: "http://localhost:4000",
      getAccessToken: () => "tok_abc",
      fetch: mockFetch,
    });

    let thrownIsolated: unknown = null;
    try {
      await goodBaseWebApiV1AccountControllerIndex({
        client: isolated,
        throwOnError: true,
      });
    } catch (error) {
      thrownIsolated = error;
    }

    expect(thrownIsolated).toBeInstanceOf(ApiError);
    expect((thrownIsolated as ApiError).status).toBe(403);
    expect((thrownIsolated as ApiError).detail).toBe("Forbidden");

    configureGoodBaseClient({
      baseUrl: "http://localhost:4000",
      getAccessToken: () => "tok_abc",
      fetch: mockFetch,
    });
    const shared = configureGoodBaseClient({
      baseUrl: "http://localhost:4000",
      getAccessToken: () => "tok_abc",
      fetch: mockFetch,
    });
    const activeErrorInterceptors =
      shared.interceptors.error.fns.filter(Boolean);
    expect(activeErrorInterceptors).toHaveLength(1);

    let thrownShared: unknown = null;
    try {
      await goodBaseWebApiV1AccountControllerIndex({ throwOnError: true });
    } catch (error) {
      thrownShared = error;
    }
    expect(thrownShared).toBeInstanceOf(ApiError);
    expect((thrownShared as ApiError).status).toBe(403);
  });
});

test("isolated clients apply scoped defaults and interceptors per instance", async () => {
  const seen: Request[] = [];
  const build = (tenant: string) =>
    createGoodBaseClient({
      baseUrl: "https://example.com",
      getAccessToken: () => tenant,
      getAccountSlug: () => tenant,
      userScopedPaths: ["/api/v1/admin/*", /^\/api\/v1\/profile/],
      headers: () => ({ "x-tenant": tenant }),
      credentials: "include",
      requestInterceptors: [
        (req) => {
          req.headers.set("x-trace", "abc");
          return req;
        },
      ],
      responseInterceptors: [
        (res) => {
          res.headers.set("x-tag", tenant);
          return res;
        },
      ],
      fetch: (async (input: Request) => {
        seen.push(input);
        return Response.json({});
      }) as unknown as typeof fetch,
    });
  const a = build("a");
  const b = build("b");
  const result = await a.get({ url: "/api/v1/admin/list" });
  await b.get({ url: "/api/v1/profile" });
  await a.get({ url: "/api/v1/administer" });
  expect(result.response?.headers.get("x-tag")).toBe("a");
  expect(seen.map((r) => r.headers.get(ACCOUNT_HEADER))).toEqual([
    null,
    null,
    "a",
  ]);
  expect(seen.map((r) => r.headers.get("x-tenant"))).toEqual(["a", "b", "a"]);
  expect(seen[0]?.headers.get("x-trace")).toBe("abc");
  expect(seen[0]?.credentials).toBe("include");
});

test("a previous session's 401 cannot replay a request with new credentials", async () => {
  let version = 0;
  let attempts = 0;
  const request = createAuthFetch({
    baseUrl: "https://example.test",
    getIdentityVersion: () => version,
    getAccessToken: () => (version === 0 ? "first" : "second"),
    refreshAccessToken: async () => "refreshed",
    fetch: (async (_request: Request) => {
      attempts++;
      version++;
      return new Response(null, { status: 401 });
    }) as typeof fetch,
  });
  const response = await request("https://example.test/api/v1/widgets", {
    method: "POST",
  });
  expect(response.status).toBe(401);
  expect(attempts).toBe(1);
});

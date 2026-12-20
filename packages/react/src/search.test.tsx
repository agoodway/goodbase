import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { AuthStore, type StorageLike } from "@agoodway/goodbase-api-client";
import {
  QueryClientProvider,
  focusManager,
  onlineManager,
} from "@tanstack/react-query";
import { Window } from "happy-dom";
import { act } from "react";
import { type Root, createRoot } from "react-dom/client";
import { AuthProvider } from "./auth";
import { createGoodBaseQueryClient } from "./query_client";
import {
  type ResolvedRecords,
  useInfiniteSearch,
  useResolvedRecords,
  useRetrieval,
  useSearch,
  useSimilar,
} from "./search";

const CONFIG = {
  goodbaseUrl: "http://localhost:4000",
  oauthClientId: "22222222-2222-4222-8222-222222222222",
  oauthScopes: "api:read",
  redirectUri: "http://localhost:3000/auth/callback",
};
const LIMITS = {
  suggest_default: 8,
  suggest_max: 25,
  search_default: 20,
  search_max: 100,
  resolve_max: 100,
  term_max: 500,
};

class MemoryStorage implements StorageLike {
  private readonly map = new Map<string, string>();
  getItem(key: string) {
    return this.map.get(key) ?? null;
  }
  setItem(key: string, value: string) {
    this.map.set(key, value);
  }
  removeItem(key: string) {
    this.map.delete(key);
  }
}

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });

interface Call {
  path: string;
  body: {
    [key: string]: unknown;
    ids?: string[];
    filters?: Record<string, unknown>;
    after?: string;
  } | null;
  account: string | null;
  signal: AbortSignal;
  respond: (body: unknown, status?: number) => Promise<void>;
}

/** A server whose responses the test releases in any order, ignoring aborts. */
function server() {
  const calls: Call[] = [];
  const fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
    const request = new Request(input, init);
    const body =
      request.method === "POST"
        ? ((await request.clone().json()) as Call["body"])
        : null;
    return new Promise<Response>((resolve) => {
      calls.push({
        path: new URL(request.url).pathname,
        body,
        account: request.headers.get("x-goodbase-account"),
        signal: request.signal,
        respond: async (data, status = 200) => {
          resolve(json(data, status));
          await flush();
        },
      });
    });
  }) as typeof globalThis.fetch;
  const take = (path: string) => {
    const index = calls.findIndex((call) => call.path === path);
    if (index < 0) throw new Error(`no pending ${path}`);
    return calls.splice(index, 1)[0] as Call;
  };
  return { calls, fetch, take };
}

async function flush() {
  for (let i = 0; i < 5; i++)
    await act(async () => {
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
}

const hit = (id: string, resource = "cities") => ({
  resource,
  id,
  title: `City ${id}`,
  metadata: {},
  highlights: {},
});

describe("search hooks", () => {
  let browser: Window;
  let root: Root;
  let api: ReturnType<typeof server>;
  let store: AuthStore;

  beforeEach(async () => {
    browser = new Window({ url: "http://localhost:3000/" });
    Object.assign(globalThis, {
      IS_REACT_ACT_ENVIRONMENT: true,
      window: browser,
      document: browser.document,
      HTMLElement: browser.HTMLElement,
    });
    root = createRoot(
      browser.document.body.appendChild(
        browser.document.createElement("div"),
      ) as unknown as HTMLElement,
    );
    api = server();
    store = new AuthStore({
      config: CONFIG,
      storage: new MemoryStorage(),
      fetch: (async () =>
        json({
          access_token: "at_1",
          refresh_token: "rt_1",
          token_type: "Bearer",
          expires_in: 3600,
        })) as unknown as typeof globalThis.fetch,
    });
    const url = new URL(await store.startLogin());
    await store.handleCallback(
      new URLSearchParams({
        code: "code",
        state: url.searchParams.get("state") ?? "",
        iss: CONFIG.goodbaseUrl,
      }),
    );
  });

  afterEach(async () => {
    await act(async () => root.unmount());
    await browser.close();
  });

  async function mount(
    node: () => React.ReactNode,
    queryClient = createGoodBaseQueryClient(),
  ) {
    const render = async () =>
      act(async () =>
        root.render(
          <AuthProvider
            store={store}
            config={CONFIG}
            queryClient={queryClient}
            clientConfig={{ fetch: api.fetch }}
          >
            <QueryClientProvider client={queryClient}>
              {node()}
            </QueryClientProvider>
          </AuthProvider>,
        ),
      );
    await render();
    await flush();
    return render;
  }

  test("explicit requests never repeat after timeout, provider failure, focus or reconnect", async () => {
    const queryClient = createGoodBaseQueryClient({
      defaultOptions: {
        mutations: { retry: 2, retryDelay: 0, networkMode: "online" },
      },
    });
    let run!: () => void;
    let failed = false;
    function Probe() {
      const retrieve = useRetrieval({ accountSlug: "acme" });
      const similar = useSimilar({ accountSlug: "acme" });
      failed = retrieve.isError && similar.isError;
      run = () => {
        retrieve.mutate({ q: "billing", count_mode: "estimated" });
        similar.mutate({ resource: "cities", q: "London" });
      };
      return null;
    }
    const render = await mount(() => <Probe />, queryClient);
    expect(api.calls).toHaveLength(0);
    onlineManager.setOnline(false);
    try {
      await act(async () => run());
      await flush();
      await api.take("/api/v1/search/retrieve").respond({}, 504);
      await api.take("/api/v1/search/similar").respond({}, 503);
      await render();
      focusManager.setFocused(false);
      focusManager.setFocused(true);
    } finally {
      onlineManager.setOnline(true);
      focusManager.setFocused(undefined);
    }
    await flush();
    expect(failed).toBe(true);
    expect(api.calls).toHaveLength(0);
  });

  test("ranked results are idle on the first render after account or identity changes", async () => {
    let accountSlug = "acme";
    let run!: () => void;
    const history: string[] = [];
    function Probe() {
      const retrieve = useRetrieval({ accountSlug });
      const similar = useSimilar({ accountSlug });
      for (const result of [retrieve, similar]) {
        history.push(result.status);
        if (result.isIdle) {
          expect(result.variables).toBeUndefined();
          expect(result.data).toBeUndefined();
        }
      }
      run = () => {
        retrieve.mutate({ q: "London" });
        similar.mutate({ resource: "cities", q: "London" });
      };
      return null;
    }
    const render = await mount(() => <Probe />);
    for (const change of ["account", "identity"]) {
      await act(async () => run());
      await flush();
      for (const action of ["retrieve", "similar"]) {
        const call = api.take(`/api/v1/search/${action}`);
        expect(call.account).toBe(accountSlug);
        await call.respond({ data: [hit(accountSlug)] });
      }
      expect(history.slice(-2)).toEqual(["success", "success"]);
      history.length = 0;
      if (change === "account") {
        accountSlug = "globex";
        await render();
      } else {
        await act(async () => store.setApiKey("second-user", "admin"));
      }
      expect(new Set(history)).toEqual(new Set(["idle"]));
    }
  });

  test("only the latest filters confirm absence, whatever order responses arrive in", async () => {
    let filters = { country_id: "us" };
    let seen: ResolvedRecords<string> | null = null;
    function Probe() {
      seen = useResolvedRecords({
        accountSlug: "acme",
        resource: "cities",
        ids: ["7"],
        filters,
      });
      return null;
    }
    const rerender = await mount(() => <Probe />);
    await api
      .take("/api/v1/search/resources")
      .respond({ data: [], limits: LIMITS });
    const first = api.take("/api/v1/search/resolve");
    filters = { country_id: "ca" };
    await rerender();
    await flush();
    const second = api.take("/api/v1/search/resolve");
    filters = { country_id: "us" };
    await rerender();
    await flush();
    const third = api.take("/api/v1/search/resolve");
    expect(
      [first, second, third].map((call) => call.body?.filters?.country_id),
    ).toEqual(["us", "ca", "us"]);

    await third.respond({ data: [hit("7")] });
    await second.respond({ data: [] });
    await first.respond({ data: [] });
    const result = seen as unknown as ResolvedRecords<string>;
    expect(result.confirmed).toBe(true);
    expect(result.missing).toEqual([]);
    expect([...result.records.keys()]).toEqual(["7"]);
  });

  test("absence waits for every batch, survives a failed batch and keeps selection order", async () => {
    const ids = Array.from({ length: 101 }, (_, i) => String(101 - i));
    const history: string[][] = [];
    let seen: ResolvedRecords<string> | null = null;
    function Probe() {
      seen = useResolvedRecords({
        accountSlug: "acme",
        resource: "cities",
        ids,
      });
      if (seen.confirmed) history.push(seen.missing);
      return null;
    }
    await mount(() => <Probe />);
    await api
      .take("/api/v1/search/resources")
      .respond({ data: [], limits: LIMITS });
    const batches = [
      api.take("/api/v1/search/resolve"),
      api.take("/api/v1/search/resolve"),
    ];
    expect(batches.map((call) => call.body?.ids?.length).sort()).toEqual([
      1, 100,
    ]);
    const [big, small] =
      batches[0]?.body?.ids?.length === 100 ? batches : [...batches].reverse();

    await small?.respond(
      { errors: { detail: "Search is temporarily unavailable" } },
      503,
    );
    await big?.respond({
      data: ids
        .slice(1, 100)
        .reverse()
        .map((id) => hit(id)),
    });
    let result = seen as unknown as ResolvedRecords<string>;
    expect(result.isError).toBe(true);
    expect(result.confirmed).toBe(false);
    expect(result.missing).toEqual([]);
    expect(history).toEqual([]);

    await act(async () => result.retry());
    await api.take("/api/v1/search/resolve").respond({ data: [] });
    result = seen as unknown as ResolvedRecords<string>;
    expect(result.confirmed).toBe(true);
    expect(result.missing).toEqual(["101", "1"]);
    expect(ids.filter((id) => result.records.has(id))).toEqual(
      ids.slice(1, 100),
    );
    expect(new Set(history.map((missing) => missing.join()))).toEqual(
      new Set(["101,1"]),
    );
  });

  test("batches follow a lower server resolve limit", async () => {
    function Probe() {
      useResolvedRecords({
        accountSlug: "acme",
        resource: "cities",
        ids: ["1", "2", "3"],
      });
      return null;
    }
    await mount(() => <Probe />);
    expect(api.calls.map((call) => call.path)).toEqual([
      "/api/v1/search/resources",
    ]);
    await api.take("/api/v1/search/resources").respond({
      data: [],
      limits: { ...LIMITS, resolve_max: 2 },
    });
    expect(api.calls.map((call) => call.body?.ids)).toEqual([
      ["1", "2"],
      ["3"],
    ]);
  });

  test("a refreshed first page replaces expansions and cancels outstanding pages", async () => {
    let state: ReturnType<typeof useInfiniteSearch>;
    const current = () => state;
    function Probe() {
      state = useInfiniteSearch({
        accountSlug: "acme",
        resource: "cities",
        q: "  port ",
        filters: { code: " OR " },
      });
      return null;
    }
    await mount(() => <Probe />);
    const first = api.take("/api/v1/search");
    expect(first.body).toEqual({
      resource: "cities",
      q: "port",
      filters: { code: " OR " },
    });
    await first.respond({ data: [hit("1")], next_after: "a" });
    await act(async () => current().loadMore());
    await api
      .take("/api/v1/search")
      .respond({ data: [hit("2")], next_after: "b" });
    await act(async () => current().loadMore());
    const pending = api.take("/api/v1/search");
    await act(async () => {
      void current().refetch();
    });
    await api
      .take("/api/v1/search")
      .respond({ data: [hit("2")], next_after: "fresh" });
    expect(pending.signal.aborted).toBe(true);
    await pending.respond({ data: [hit("3")], next_after: null });
    expect(current().results.map((hit) => hit.id)).toEqual(["2"]);
    await act(async () => current().loadMore());
    expect(api.take("/api/v1/search").body?.after).toBe("fresh");
  });

  test("returning to a cached search can restart interrupted pagination", async () => {
    let q = "port";
    let state: ReturnType<typeof useInfiniteSearch>;
    const current = () => state;
    function Probe() {
      state = useInfiniteSearch({ accountSlug: "acme", resource: "cities", q });
      return null;
    }
    const render = await mount(() => <Probe />);
    await api
      .take("/api/v1/search")
      .respond({ data: [hit("1")], next_after: "a" });
    await act(async () => current().loadMore());
    const pending = api.take("/api/v1/search");
    q = "";
    await render();
    expect(pending.signal.aborted).toBe(true);
    q = "port";
    await render();
    expect(current().isFetchingMore).toBe(false);
    await act(async () => current().loadMore());
    expect(api.take("/api/v1/search").body?.after).toBe("a");
  });

  test("indexed pages keep the mode and one cursor across resources", async () => {
    const body = {
      q: "acme",
      mode: "indexed" as const,
      resources: ["customers", "projects"],
    };
    let state: ReturnType<typeof useInfiniteSearch>;
    const current = () => state;
    function Probe() {
      state = useInfiniteSearch({ accountSlug: "acme", ...body });
      return null;
    }
    await mount(() => <Probe />);
    const first = api.take("/api/v1/search");
    expect(first.body).toEqual(body);
    await first.respond({ data: [hit("1", "projects")], next_after: "p1" });
    await act(async () => state.loadMore());
    const more = api.take("/api/v1/search");
    expect(more.body).toEqual({ ...body, after: "p1" });
    await more.respond({ data: [hit("1", "customers")], next_after: null });
    expect(current().results.map((item) => item.resource)).toEqual([
      "projects",
      "customers",
    ]);
    expect(current().hasMore).toBe(false);
  });

  test("groups expand and retry independently with the original request", async () => {
    let state: ReturnType<typeof useInfiniteSearch> | null = null;
    function Probe() {
      state = useInfiniteSearch({
        accountSlug: "acme",
        q: "acme",
        resources: ["customers", "projects"],
        limit: 2,
      });
      return null;
    }
    await mount(() => <Probe />);
    await api.take("/api/v1/search").respond({
      data: [hit("1", "customers"), hit("2", "customers")],
      groups: [
        {
          resource: "customers",
          label: "Customers",
          status: "ok",
          next_after: "c1",
        },
        {
          resource: "projects",
          label: "Projects",
          status: "failed",
          reason: "timeout",
          retry_after: "p0",
        },
      ],
      partial: true,
      warnings: [{ resource: "projects", reason: "timeout" }],
    });
    const current = () =>
      state as unknown as ReturnType<typeof useInfiniteSearch>;
    expect(current().partial).toBe(true);

    await act(async () => {
      current().groups[0]?.loadMore();
      current().groups[0]?.loadMore();
    });
    expect(current().groups[0]?.isFetching).toBe(true);
    const more = api.take("/api/v1/search");
    expect(api.calls).toEqual([]);
    expect(more.body).toEqual({
      q: "acme",
      resources: ["customers", "projects"],
      limit: 2,
      group: "customers",
      after: "c1",
    });
    await more.respond({
      data: [hit("3", "customers")],
      groups: [
        {
          resource: "customers",
          label: "Customers",
          status: "ok",
          next_after: null,
        },
      ],
      partial: false,
      warnings: [],
    });
    expect(current().groups[0]?.results.map((item) => item.id)).toEqual([
      "1",
      "2",
      "3",
    ]);
    expect(current().groups[0]?.hasMore).toBe(false);
    expect(current().groups[1]?.results).toEqual([]);

    await act(async () => current().groups[1]?.loadMore());
    const retry = api.take("/api/v1/search");
    expect(retry.body?.after).toBe("p0");
    await retry.respond({
      data: [],
      groups: [
        {
          resource: "projects",
          label: "Projects",
          status: "failed",
          reason: "timeout",
          retry_after: "p0",
        },
      ],
      partial: true,
      warnings: [],
    });
    expect(current().groups[1]?.status).toBe("failed");
    expect(current().groups[1]?.hasMore).toBe(true);

    await act(async () => current().groups[1]?.loadMore());
    await api.take("/api/v1/search").respond({
      data: [hit("9", "projects")],
      groups: [
        {
          resource: "projects",
          label: "Projects",
          status: "ok",
          next_after: null,
        },
      ],
      partial: false,
      warnings: [],
    });
    expect(current().groups[1]?.results.map((item) => item.id)).toEqual(["9"]);
    expect(current().partial).toBe(false);
    expect(current().results.map((item) => item.id)).toEqual([
      "1",
      "2",
      "3",
      "9",
    ]);
  });

  test("a late response from the previous account never appears under the new one", async () => {
    let account = "acme";
    let data: unknown = "unset";
    function Probe() {
      data = useSearch({
        accountSlug: account,
        q: "acme",
        resource: "customers",
      }).data;
      return null;
    }
    const rerender = await mount(() => <Probe />);
    const acme = api.take("/api/v1/search");
    expect(acme.account).toBe("acme");
    account = "globex";
    await rerender();
    await flush();
    expect(acme.signal.aborted).toBe(true);
    await acme.respond({ data: [hit("1", "customers")], next_after: null });
    expect(data).toBeUndefined();
    const globex = api.take("/api/v1/search");
    expect(globex.account).toBe("globex");
    await globex.respond({ data: [hit("2", "customers")], next_after: null });
    expect(
      (data as { data: { id: string }[] }).data.map((item) => item.id),
    ).toEqual(["2"]);
  });
});

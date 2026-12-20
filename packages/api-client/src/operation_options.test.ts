import { expect, test } from "bun:test";
import {
  MutationObserver,
  QueryClient,
  QueryObserver,
} from "@tanstack/react-query";
import { ACCOUNT_HEADER, createGoodBaseClient, goodbase } from "./index";
import { mutation } from "./operation_options";

const scope = { userId: "u1", accountId: "id-a", accountSlug: "alpha" };
const files = goodbase.goodBaseWebApiV1FileControllerIndex;
const detail = goodbase.goodBaseWebApiV1FileControllerShow;

test("user-scoped requests remove configured account headers", async () => {
  const client = createGoodBaseClient({
    baseUrl: "https://api.example.com",
    getAccessToken: () => "token",
    headers: { [ACCOUNT_HEADER]: "alpha" },
    fetch: (async (input) => {
      expect(new Request(input).headers.has(ACCOUNT_HEADER)).toBe(false);
      return Response.json({ data: [] });
    }) as typeof fetch,
  });
  const accounts = goodbase.goodBaseWebApiV1AccountControllerIndex;
  await new QueryClient().fetchQuery(
    accounts.queryOptions({ client, userId: "u1" }, {}),
  );
});

function api(
  respond: (request: Request) => Response | Promise<Response>,
  baseUrl = "https://api.example.com",
) {
  return createGoodBaseClient({
    baseUrl,
    getAccessToken: () => "token",
    refreshAccessToken: async () => "rotated",
    getAccountSlug: () => "default",
    fetch: (async (input) => respond(new Request(input))) as typeof fetch,
  });
}

test("cursor options keep filters and account selection, and stop on a null cursor", async () => {
  const seen: URLSearchParams[] = [];
  const client = api((request) => {
    expect(request.headers.get(ACCOUNT_HEADER)).toBe("alpha");
    seen.push(new URL(request.url).searchParams);
    return Response.json({
      data: [],
      next_after: seen.length === 1 ? "next" : null,
    });
  });
  const args = { query: { filename: "logo" } };
  const options = files.infiniteQueryOptions({ ...scope, client }, args);
  expect(options.meta).toMatchObject({
    permission: "files:view",
    scope: "api:read",
    persist: true,
  });
  expect(options.staleTime).toBe(30_000);
  expect(options.queryKey).not.toEqual(
    files.queryOptions({ ...scope, client }, args).queryKey,
  );
  const data = await new QueryClient().fetchInfiniteQuery({
    ...options,
    pages: 3,
  });
  expect(data.pages.map((page) => page.next_after)).toEqual(["next", null]);
  expect(seen.map((params) => Object.fromEntries(params))).toEqual([
    { filename: "logo" },
    { filename: "logo", after: "next" },
  ]);
});

test("file mutation invalidates all matching lists and details only on success in its original scope", async () => {
  let success = false;
  const client = api(() => new Response(null, { status: success ? 204 : 403 }));
  const current = { ...scope, client };
  const affected = [
    files.queryOptions(current, {}),
    files.queryOptions(current, { query: { limit: 2 } }),
    files.infiniteQueryOptions(current, {}),
    detail.queryOptions(current, { path: { id: "f" } }),
  ];
  const unaffected = [
    files.queryOptions(
      { ...current, accountId: "id-b", accountSlug: "beta" },
      {},
    ),
    files.queryOptions({ ...current, userId: "u2" }, {}),
    files.queryOptions(
      {
        ...scope,
        client: api(() => Response.json({}), "https://other.example.com"),
      },
      {},
    ),
    goodbase.goodBaseWebApiV1NotificationControllerIndex.queryOptions(
      current,
      {},
    ),
  ];
  const cache = new QueryClient();
  const all = [...affected, ...unaffected];
  for (const { queryKey } of all)
    cache.getQueryCache().build(cache, { queryKey });
  expect(cache.getQueryCache().getAll()).toHaveLength(all.length);
  const deletion = new MutationObserver(
    cache,
    goodbase.goodBaseWebApiV1FileControllerDelete.mutationOptions(current),
  );
  const args = { path: { id: "f" } };
  await expect(deletion.mutate(args)).rejects.toMatchObject({ status: 403 });
  for (const { queryKey } of all)
    expect(cache.getQueryState(queryKey)?.isInvalidated).toBe(false);
  success = true;
  await deletion.mutate(args);
  for (const { queryKey } of affected)
    expect(cache.getQueryState(queryKey)?.isInvalidated).toBe(true);
  for (const { queryKey } of unaffected)
    expect(cache.getQueryState(queryKey)?.isInvalidated).toBe(false);
});

test("a delete during the first file GET waits for a fresh list", async () => {
  const first = Promise.withResolvers<Response>();
  const started = Promise.withResolvers<void>();
  const invalidated = Promise.withResolvers<void>();
  let reads = 0;
  const client = api((request) => {
    if (request.method === "DELETE") return new Response(null, { status: 204 });
    if (++reads === 1) {
      started.resolve();
      return first.promise;
    }
    return Response.json({ data: [], next_after: null });
  });
  const current = { ...scope, client };
  const cache = new QueryClient();
  const list = new QueryObserver(cache, files.queryOptions(current, {}));
  const stop = list.subscribe(() => {});
  const off = cache.getQueryCache().subscribe((event) => {
    if (event.type === "updated" && event.action.type === "invalidate")
      invalidated.resolve();
  });
  try {
    await started.promise;
    const deletion = new MutationObserver(
      cache,
      goodbase.goodBaseWebApiV1FileControllerDelete.mutationOptions(current),
    );
    const done = deletion.mutate({ path: { id: "f" } });
    await invalidated.promise;
    first.resolve(Response.json({ data: [{ id: "f" }], next_after: null }));
    await done;
    expect(list.getCurrentResult().data?.data).toEqual([]);
    expect(reads).toBe(2);
  } finally {
    off();
    stop();
    cache.clear();
  }
});

test("a signed URL is an explicit action even though the SDK uses GET", async () => {
  const requests: Request[] = [];
  const client = api((request) => {
    requests.push(request);
    return new Response(null, { status: 401 });
  });
  const cache = new QueryClient({
    defaultOptions: {
      mutations: { retry: 2, retryDelay: 0, networkMode: "online" },
    },
  });
  const action = goodbase.goodBaseWebApiV1FileControllerUrl;
  expect("queryOptions" in action).toBe(false);
  const observer = new MutationObserver(
    cache,
    action.mutationOptions({ ...scope, client }),
  );
  expect(observer.options.networkMode).toBe("always");
  expect(observer.options.meta?.persist).toBe(false);
  await expect(observer.mutate({ path: { id: "f" } })).rejects.toMatchObject({
    status: 401,
  });
  expect(requests).toHaveLength(1);
  expect(requests[0]?.redirect).toBe("error");
  expect(cache.getQueryCache().getAll()).toHaveLength(0);
});

test("a write sends its declared Idempotency-Key with the account header", async () => {
  const requests: Request[] = [];
  const client = api((request) => {
    requests.push(request);
    return Response.json({ data: { read_count: 1 } }, { status: 200 });
  });
  const write = mutation<
    "account",
    {
      body: { all: boolean };
      headers?: { "Idempotency-Key"?: string; [key: string]: unknown };
    },
    { data: { read_count: number } }
  >(
    {
      id: "idempotentNotificationRead",
      path: "/api/v1/notifications/read",
      method: "post",
      audience: "account",
      scope: "api:write",
      policy: { kind: "mutation", invalidates: ["notifications"] },
    },
    async (options) => {
      const response = await client.post({
        url: "/api/v1/notifications/read",
        ...(options as Record<string, unknown>),
      });
      return { data: response.data as { data: { read_count: number } } };
    },
  );
  const observer = new MutationObserver(
    new QueryClient(),
    write.mutationOptions({ ...scope, client }),
  );
  await observer.mutate({
    body: { all: true },
    headers: {
      "Idempotency-Key": "k-1",
      [ACCOUNT_HEADER]: "other",
      "X-Other": "untrusted",
    },
  });
  expect(requests[0]?.headers.has("X-Other")).toBe(false);
  expect(requests[0]?.headers.get("Idempotency-Key")).toBe("k-1");
  expect(requests[0]?.headers.get(ACCOUNT_HEADER)).toBe("alpha");
  expect(await requests[0]?.json()).toEqual({ all: true });
});

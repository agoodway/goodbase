import {
  type QueryClient,
  type QueryKey,
  type UseMutationOptions,
  infiniteQueryOptions,
  isCancelledError,
  queryOptions,
} from "@tanstack/react-query";
import type { Operation } from "../codegen/contract";
import { accountHeaders, operationFetch } from "./client";
import type { Client } from "./generated/client";
import { client as defaultClient } from "./generated/client.gen";

type Audience = Operation["audience"];
type Scoped<A extends Audience> = Operation & { audience: A };
type Scope<A extends Audience> = { client?: Client } & (A extends "account"
  ? { userId: string; accountId: string; accountSlug: string }
  : A extends "public"
    ? { userId?: string }
    : { userId: string });

// Only API arguments belong in cache keys, never clients, headers or tokens.
type Input = {
  body?: unknown;
  path?: unknown;
  query?: Record<string, unknown>;
};
type Args<O extends Input | undefined> = Pick<NonNullable<O>, keyof Input>;
// A write may also take a declared header, such as its Idempotency-Key.
type Write = Input & { headers?: unknown };
type WriteArgs<O extends Write | undefined> = Pick<
  NonNullable<O>,
  keyof Write & keyof NonNullable<O>
>;
type Sdk<O, T> = (options: O) => Promise<{ data: T }>;

function idempotencyHeader(headers: unknown): Record<string, string> {
  if (!headers || typeof headers !== "object") return {};
  if (!("Idempotency-Key" in headers)) return {};
  const key = headers["Idempotency-Key"];
  return typeof key === "string" ? { "Idempotency-Key": key } : {};
}

function bind<O extends Input | undefined, T>(
  op: Operation,
  sdk: Sdk<O, T>,
  scope: Scope<Audience>,
) {
  const { audience, permission, policy, id } = op;
  const { client = defaultClient, userId } = scope;
  const { baseUrl, fetch = globalThis.fetch } = client.getConfig();
  const account =
    audience === "account" && "accountId" in scope ? scope : undefined;
  if (
    (audience !== "public" && !userId) ||
    (audience === "account" && (!account?.accountId || !account.accountSlug))
  ) {
    throw new Error(`Missing ${audience} scope for ${id}`);
  }
  const action = policy.kind === "action";
  const options = {
    client,
    baseUrl,
    fetch: operationFetch(fetch, { account: !!account, action }),
    headers: account && accountHeaders(account.accountSlug),
    throwOnError: true,
    ...(action && { cache: "no-store", redirect: "error" }),
  };
  const prefix = [audience, [baseUrl, userId], account?.accountId ?? null];
  const query = policy.kind === "query" ? policy : undefined;
  const stale = query?.cache?.stale_seconds;
  const meta = {
    audience,
    permission,
    scope: op.scope,
    kind: policy.kind,
    resource: query?.resource,
    persist: query?.cache?.persist === true,
  };
  const resourceKey = [...prefix, meta.resource];
  return {
    prefix,
    resourceKey,
    meta,
    query(args: Input, mode: "page" | "infinite") {
      const { body, path, query } = args;
      return {
        queryKey: [...resourceKey, id, mode, { body, path, query }],
        meta,
        ...(stale !== undefined && { staleTime: stale * 1000 }),
      };
    },
    async run({ body, path, query, headers }: Write, signal?: AbortSignal) {
      const args: Input = { body, path, query };
      const { data } = await sdk({
        ...(args as O),
        signal,
        ...options,
        // The scope's account header wins over a caller's.
        headers: {
          ...idempotencyHeader(headers),
          ...options.headers,
        },
      });
      return data;
    },
  };
}

export function query<A extends Audience, O extends Input | undefined, T>(
  op: Scoped<A>,
  sdk: Sdk<O, T>,
) {
  return {
    resourceKey(scope: Scope<A>) {
      return bind(op, sdk, scope).resourceKey;
    },
    queryOptions(scope: Scope<A>, args: Args<O>) {
      const request = bind(op, sdk, scope);
      return queryOptions<T>({
        ...request.query(args, "page"),
        queryFn: ({ signal }) => request.run(args, signal),
      });
    },
  };
}

export function cursorQuery<A extends Audience, O extends Input | undefined, T>(
  op: Scoped<A> & { policy: { pagination: { parameter: string } } },
  sdk: Sdk<O, T>,
  next: (page: T) => string | null | undefined,
) {
  const { parameter } = op.policy.pagination;
  return {
    ...query(op, sdk),
    infiniteQueryOptions(scope: Scope<A>, args: Args<O>) {
      const request = bind(op, sdk, scope);
      return infiniteQueryOptions({
        ...request.query(args, "infinite"),
        initialPageParam: args.query?.[parameter] as string | undefined,
        getNextPageParam: next,
        queryFn: ({ signal, pageParam }) =>
          request.run(
            {
              ...args,
              query: { ...args.query, [parameter]: pageParam },
            },
            signal,
          ),
      });
    },
  };
}

// TanStack joins an in-flight first fetch and clears isInvalidated on success.
// Share one trailing refresh per request, not per key: another write during
// that refresh must schedule another read.
const trailing = new WeakMap<Promise<unknown>, Promise<void>>();

export async function invalidateResource(
  client: QueryClient,
  queryKey: QueryKey,
) {
  const cache = client.getQueryCache();
  const work: Promise<void>[] = [];
  for (const query of cache.findAll({ queryKey, fetchStatus: "fetching" })) {
    const request = query.promise;
    if (!request || query.isStatic()) continue;
    let refresh = trailing.get(request);
    if (!refresh) {
      const invalidate = (cancelled: boolean) =>
        client.invalidateQueries(
          {
            queryKey: query.queryKey,
            exact: true,
            predicate: (q) => q === query && !q.isStatic(),
            refetchType: cancelled ? "none" : "active",
          },
          { cancelRefetch: false },
        );
      refresh = request.then(
        () => invalidate(false),
        (error) => invalidate(isCancelledError(error)),
      );
      trailing.set(request, refresh);
    }
    if (query.isActive()) work.push(refresh);
  }
  work.push(
    client.invalidateQueries(
      { queryKey, predicate: (q) => !q.isStatic() },
      { cancelRefetch: false },
    ),
  );
  await Promise.all(work);
}

export function mutation<A extends Audience, O extends Write | undefined, T>(
  op: Scoped<A>,
  sdk: Sdk<O, T>,
) {
  return {
    mutationOptions(
      scope: Scope<A>,
    ): UseMutationOptions<T, Error, WriteArgs<O>> &
      Required<Pick<UseMutationOptions<T, Error, WriteArgs<O>>, "mutationFn">> {
      const { meta, prefix, run } = bind(op, sdk, scope);
      const resources =
        op.policy.kind === "mutation" ? op.policy.invalidates : undefined;
      return {
        mutationKey: [...prefix, op.id],
        meta,
        mutationFn: (args) => run(args),
        retry: false,
        networkMode: "always",
        ...(op.policy.kind === "action" && { gcTime: 0 }),
        async onSuccess(_data, _args, _result, { client }) {
          await Promise.all(
            (resources ?? []).map((resource) =>
              invalidateResource(client, [...prefix, resource]),
            ),
          );
        },
      };
    },
  };
}

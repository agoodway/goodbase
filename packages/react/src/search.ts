import {
  ApiError,
  accountHeaders,
  client,
} from "@agoodway/goodbase-api-client";
import {
  type DefaultError,
  MutationObserver,
  type UseMutationResult,
  noop,
  shouldThrowError,
  useQueries,
  useQuery,
  useQueryClient,
} from "@tanstack/react-query";
import {
  useCallback,
  useEffect,
  useMemo,
  useRef,
  useState,
  useSyncExternalStore,
} from "react";
import { useAuth } from "./auth";
import type {
  FlatSearchResponse,
  GroupedSearchResponse,
  RetrievalResponse,
  SearchGroup,
  SearchResourceList,
  SearchResult,
  SimilarResponse,
} from "./search_wire";

export type * from "./search_wire";

/**
 * Typed search resources. Products augment it with the definitions
 * `just export-client-contract <dir>` generates from the Search catalog:
 *
 *     declare module "@agoodway/goodbase-react" {
 *       interface SearchResourceMap extends SearchResources {}
 *     }
 */
// biome-ignore lint/suspicious/noEmptyInterface: products augment this interface.
export interface SearchResourceMap {}

type FilterValue = string | number | boolean;
interface Untyped {
  filters: Record<string, FilterValue | undefined>;
  metadata: Record<string, unknown>;
}
/** A resource name: any string until a product registers typed resources. */
export type SearchResourceName = [keyof SearchResourceMap] extends [never]
  ? string
  : keyof SearchResourceMap & string;
/** Resources whose generated declaration grants `operation` to the API. */
export type SearchResourceFor<
  Operation extends "search" | "suggest" | "resolve" | "retrieve" | "similar",
> = [keyof SearchResourceMap] extends [never]
  ? string
  : {
      [K in keyof SearchResourceMap]: SearchResourceMap[K] extends {
        operations: infer Granted;
      }
        ? Operation extends Granted
          ? K
          : never
        : never;
    }[keyof SearchResourceMap] &
      string;
type Entry<R> = R extends keyof SearchResourceMap
  ? SearchResourceMap[R]
  : Untyped;
export type SearchFilters<R extends SearchResourceName> = Entry<R> extends {
  filters: infer F;
}
  ? F
  : never;
export type SearchHit<R extends SearchResourceName = SearchResourceName> = Omit<
  SearchResult,
  "metadata"
> & {
  metadata: Entry<R> extends { metadata: infer M } ? Partial<M> : never;
};

async function request<T>(
  url: string,
  accountSlug: string,
  signal: AbortSignal,
  body?: unknown,
): Promise<T> {
  const options = {
    security: [{ scheme: "bearer" as const, type: "http" as const }],
    url,
    signal,
    throwOnError: true as const,
    headers: {
      ...accountHeaders(accountSlug),
      ...(body === undefined ? {} : { "Content-Type": "application/json" }),
    },
  };
  const { data } =
    body === undefined
      ? await client.get(options)
      : await client.post({ ...options, body });
  return data as T;
}

export const SEARCH_STALE_TIMES = {
  resources: 300_000,
  suggest: 10_000,
  search: 30_000,
} as const;

/** Counts Unicode scalar values the way the server does. */
export function searchTermLength(q: string | undefined): number {
  return Array.from((q ?? "").trim()).length;
}

const noClientRetry = (count: number, error: unknown) =>
  !(error instanceof ApiError && error.status >= 400 && error.status < 500) &&
  count < 1;

function normalize(value: unknown): unknown {
  if (Array.isArray(value)) return value.map(normalize);
  if (value && typeof value === "object")
    return Object.fromEntries(
      Object.entries(value)
        .filter(([, item]) => item !== undefined)
        .sort(([a], [b]) => (a < b ? -1 : 1))
        .map(([key, item]) => [key, normalize(item)]),
    );
  return value;
}

/** Cache identity: who asks, in which account, for what. Never credentials. */
function useScopeKey(accountSlug: string) {
  const { store, state } = useAuth();
  const identity = store.getIdentityVersion();
  return {
    scope: useMemo(
      () => ["goodbase", "search", identity, accountSlug],
      [identity, accountSlug],
    ),
    authenticated: state.status === "authenticated",
  };
}

interface RankedRequest {
  strategy?: "keyword" | "auto" | "hybrid" | "semantic";
  limit?: number;
  filters?: Record<string, FilterValue>;
}

export type RetrievalRequest = RankedRequest & {
  q: string;
  resource?: SearchResourceFor<"retrieve">;
  resources?: SearchResourceFor<"retrieve">[];
  count_mode?: "exact" | "estimated";
  max_tokens?: number;
  format?: RetrievalResponse["format"];
  max_per_document?: number;
  surrounding_chunks?: number;
};

export type SimilarRequest = RankedRequest & {
  resource: SearchResourceFor<"similar">;
} & ({ q: string; source_id?: never } | { source_id: string; q?: never });

function useRankedRequest<Body, Response>(
  accountSlug: string,
  action: "retrieve" | "similar",
): UseMutationResult<Response, DefaultError, Body> {
  const { scope, authenticated } = useScopeKey(accountSlug);
  const queryClient = useQueryClient();
  // useMutation resets a changed key in an effect, one render too late.
  // Give each scope its own observer so even the first snapshot is isolated.
  const observer = useMemo(
    () =>
      new MutationObserver<Response, DefaultError, Body>(queryClient, {
        mutationKey: [...scope, action],
        retry: false,
        networkMode: "always",
        gcTime: 0,
        mutationFn: (body) => {
          if (!authenticated || !accountSlug)
            throw new Error("Select an account first");
          return request<Response>(
            `/api/v1/search/${action}`,
            accountSlug,
            new AbortController().signal,
            body,
          );
        },
      }),
    [queryClient, scope, action, authenticated, accountSlug],
  );
  const result = useSyncExternalStore(
    useCallback((notify) => observer.subscribe(notify), [observer]),
    () => observer.getCurrentResult(),
    () => observer.getCurrentResult(),
  );
  const mutateAsync = result.mutate;
  const mutate = useCallback(
    (...args: Parameters<typeof mutateAsync>) => {
      mutateAsync(...args).catch(noop);
    },
    [mutateAsync],
  );
  if (
    result.error &&
    shouldThrowError(observer.options.throwOnError, [result.error])
  )
    throw result.error;
  return { ...result, mutate, mutateAsync };
}

/** Call mutate only from an explicit user action. */
export function useRetrieval({ accountSlug }: { accountSlug: string }) {
  return useRankedRequest<RetrievalRequest, RetrievalResponse>(
    accountSlug,
    "retrieve",
  );
}

/** Does not transmit form input until mutate is called. */
export function useSimilar({ accountSlug }: { accountSlug: string }) {
  return useRankedRequest<SimilarRequest, SimilarResponse>(
    accountSlug,
    "similar",
  );
}

function useDebounced<T>(value: T, ms: number): T {
  const [debounced, setDebounced] = useState(value);
  useEffect(() => {
    if (ms <= 0) return setDebounced(value);
    const timer = setTimeout(() => setDebounced(value), ms);
    return () => clearTimeout(timer);
  }, [value, ms]);
  return ms <= 0 ? value : debounced;
}

export interface UseSearchResourcesOptions {
  accountSlug: string;
  enabled?: boolean;
}
/** Resources this caller may use now, with their filters and the server's limits. */
export function useSearchResources({
  accountSlug,
  enabled = true,
}: UseSearchResourcesOptions) {
  const { scope, authenticated } = useScopeKey(accountSlug);
  return useQuery({
    queryKey: [...scope, "resources"],
    enabled: enabled && authenticated,
    staleTime: SEARCH_STALE_TIMES.resources,
    retry: noClientRetry,
    queryFn: ({ signal }) =>
      request<SearchResourceList>(
        "/api/v1/search/resources",
        accountSlug,
        signal,
      ),
  });
}

interface PickerOptions<R extends SearchResourceName> {
  accountSlug: string;
  resource: R;
  /** A declared profile; `typeahead` always exists. */
  profile?: string;
  filters?: SearchFilters<R>;
  enabled?: boolean;
}

export interface UseSuggestionsOptions<R extends SearchResourceName>
  extends PickerOptions<R> {
  q: string;
  limit?: number;
  debounce?: number;
  minChars?: number;
}
/** Debounced typeahead for one resource. Short terms send no request. */
export function useSuggestions<R extends SearchResourceFor<"suggest">>({
  accountSlug,
  resource,
  q,
  profile = "typeahead",
  filters,
  limit,
  debounce = 200,
  minChars,
  enabled = true,
}: UseSuggestionsOptions<R>) {
  const { scope, authenticated } = useScopeKey(accountSlug);
  const term = useDebounced(q.trim(), debounce);
  const body = normalize({
    resource,
    q: term,
    profile,
    filters,
    limit,
    min_chars: minChars,
  });
  const query = useQuery({
    queryKey: [...scope, "suggest", body],
    enabled:
      enabled && authenticated && searchTermLength(term) >= (minChars ?? 2),
    staleTime: SEARCH_STALE_TIMES.suggest,
    retry: noClientRetry,
    queryFn: async ({ signal }) =>
      (
        await request<{ data: SearchHit<R>[] }>(
          "/api/v1/search/suggest",
          accountSlug,
          signal,
          body,
        )
      ).data,
  });
  return { ...query, isDebouncing: term !== q.trim() };
}

export interface SearchParams {
  accountSlug: string;
  q: string;
  /** Indexed search ranks all resources together. Direct search groups multiple resources. */
  mode?: "direct" | "indexed";
  resource?: SearchResourceFor<"search">;
  resources?: SearchResourceFor<"search">[];
  filters?: Record<string, FilterValue | undefined>;
  profile?: string;
  limit?: number;
  perGroup?: number;
  minChars?: number;
  highlight?: boolean;
  enabled?: boolean;
}
type SearchPage = GroupedSearchResponse | FlatSearchResponse;

function searchBody(params: SearchParams) {
  return normalize({
    q: params.q.trim(),
    mode: params.mode,
    resource: params.resource,
    resources: params.resources,
    filters: params.filters,
    profile: params.profile,
    limit: params.limit,
    per_group: params.perGroup,
    highlight: params.highlight,
  }) as Record<string, unknown>;
}

async function fetchSearch(
  accountSlug: string,
  body: Record<string, unknown>,
  signal: AbortSignal,
) {
  return request<SearchPage>("/api/v1/search", accountSlug, signal, body);
}

/** The first page of a search. Blank or short terms send no request. */
export function useSearch(params: SearchParams) {
  const { scope, authenticated } = useScopeKey(params.accountSlug);
  const body = searchBody(params);
  return useQuery({
    queryKey: [...scope, "search", body],
    enabled:
      (params.enabled ?? true) &&
      authenticated &&
      searchTermLength(params.q) >= Math.max(1, params.minChars ?? 1),
    staleTime: SEARCH_STALE_TIMES.search,
    retry: noClientRetry,
    queryFn: ({ signal }) => fetchSearch(params.accountSlug, body, signal),
  });
}

export interface SearchGroupState {
  resource: string;
  label: string;
  results: SearchHit[];
  status: "ok" | "failed";
  /** Another page exists, or a failed page can be retried. */
  hasMore: boolean;
  isFetching: boolean;
  error: unknown;
  loadMore: () => void;
}

interface Expansion {
  results: SearchHit[];
  cursor: string | null;
  status: "ok" | "failed";
  isFetching: boolean;
  error: unknown;
}

/**
 * Search with independent continuation per group. Each expansion
 * sends the original request plus `group` and `after` (only `after` for
 * flat pages), appends only that group's page, and keeps a failed
 * group's unconsumed position for retry.
 */
export function useInfiniteSearch(params: SearchParams) {
  const first = useSearch(params);
  const { scope } = useScopeKey(params.accountSlug);
  const body = searchBody(params);
  const key = JSON.stringify([...scope, body, first.dataUpdatedAt]);
  const [state, setState] = useState<{
    key: string;
    groups: Record<string, Expansion>;
  }>({ key, groups: {} });
  if (state.key !== key) setState({ key, groups: {} });
  const current = state.key === key ? state.groups : {};
  const live = useRef({
    key,
    controllers: new Set<AbortController>(),
    inflight: new Set<string>(),
  });

  useEffect(() => {
    live.current = {
      key,
      controllers: new Set<AbortController>(),
      inflight: new Set<string>(),
    };
    const { controllers } = live.current;
    return () => {
      for (const controller of controllers) controller.abort();
    };
  }, [key]);

  const page = first.data;
  const grouped = page !== undefined && "groups" in page;

  const start = (name: string): Expansion | null => {
    const expanded = current[name];
    if (expanded) return expanded;
    if (!page) return null;
    if (!grouped) {
      return {
        results: [],
        cursor: (page as FlatSearchResponse).next_after,
        status: "ok",
        isFetching: false,
        error: null,
      };
    }
    const group = (page as GroupedSearchResponse).groups.find(
      (item) => item.resource === name,
    );
    if (!group) return null;
    return {
      results: [],
      cursor:
        (group.status === "failed" ? group.retry_after : group.next_after) ??
        null,
      status: group.status,
      isFetching: false,
      error: null,
    };
  };

  const loadMore = (name: string) => {
    const from = start(name);
    const run = live.current;
    if (!from?.cursor || run.key !== key || run.inflight.has(name)) return;
    const cursor = from.cursor;
    const controller = new AbortController();
    run.inflight.add(name);
    run.controllers.add(controller);
    const commit = (change: (prior: Expansion) => Expansion) =>
      setState((prior) => {
        const groups = prior.key === key ? prior.groups : {};
        return {
          key,
          groups: { ...groups, [name]: change(groups[name] ?? from) },
        };
      });
    const settle = () => {
      run.inflight.delete(name);
      run.controllers.delete(controller);
      return live.current !== run || controller.signal.aborted;
    };
    commit((prior) => ({ ...prior, isFetching: true, error: null }));
    const request = grouped
      ? { ...body, group: name, after: cursor }
      : { ...body, after: cursor };
    fetchSearch(params.accountSlug, request, controller.signal).then(
      (next) => {
        if (settle()) return;
        const failed =
          "groups" in next &&
          next.groups.find((group: SearchGroup) => group.status === "failed");
        commit((prior) =>
          failed
            ? {
                ...prior,
                status: "failed",
                cursor: failed.retry_after ?? cursor,
                isFetching: false,
              }
            : {
                results: [...prior.results, ...(next.data as SearchHit[])],
                status: "ok",
                cursor:
                  "groups" in next
                    ? (next.groups[0]?.next_after ?? null)
                    : next.next_after,
                isFetching: false,
                error: null,
              },
        );
      },
      (error: unknown) => {
        if (settle()) return;
        commit((prior) => ({ ...prior, isFetching: false, error }));
      },
    );
  };

  const firstResults = (page?.data ?? []) as SearchHit[];
  const groups: SearchGroupState[] = grouped
    ? (page as GroupedSearchResponse).groups.map((group) => {
        const expansion = start(group.resource) as Expansion;
        return {
          resource: group.resource,
          label: group.label,
          results: [
            ...firstResults.filter((hit) => hit.resource === group.resource),
            ...expansion.results,
          ],
          status: expansion.status,
          hasMore: expansion.cursor !== null,
          isFetching: expansion.isFetching,
          error: expansion.error,
          loadMore: () => loadMore(group.resource),
        };
      })
    : [];
  const flat = !grouped && page ? start("") : null;

  return {
    ...first,
    grouped,
    groups,
    results: grouped
      ? groups.flatMap((group) => group.results)
      : [...firstResults, ...(flat?.results ?? [])],
    partial: grouped && groups.some((group) => group.status === "failed"),
    hasMore: flat ? flat.cursor !== null : false,
    isFetchingMore: flat?.isFetching ?? false,
    moreError: flat?.error ?? null,
    loadMore: () => loadMore(""),
  };
}

export interface UseResolvedRecordsOptions<R extends SearchResourceName>
  extends PickerOptions<R> {
  ids: readonly string[];
}
export interface ResolvedRecords<R extends SearchResourceName> {
  /** Confirmed visible records by ID, from completed batches. */
  records: ReadonlyMap<string, SearchHit<R>>;
  /** Every batch succeeded for the current identity, account and selection. */
  confirmed: boolean;
  /** Selected IDs the server confirmed absent, in selection order. Empty until confirmed. */
  missing: string[];
  isFetching: boolean;
  isError: boolean;
  /** Refetches failed batches at their position. */
  retry: () => void;
}

/**
 * Confirms selected IDs in ordered batches of at most the server's
 * `resolve_max` (and never above 100). Absence is reported only once every
 * batch for the current scope, selection, profile and filters succeeds.
 */
export function useResolvedRecords<R extends SearchResourceFor<"resolve">>({
  accountSlug,
  resource,
  ids,
  profile = "typeahead",
  filters,
  enabled = true,
}: UseResolvedRecordsOptions<R>): ResolvedRecords<R> {
  const { scope, authenticated } = useScopeKey(accountSlug);
  const discovery = useSearchResources({ accountSlug, enabled });
  const size = Math.min(100, discovery.data?.limits.resolve_max ?? 100);
  const ready = enabled && authenticated && !discovery.isPending;
  const batches: string[][] = [];
  for (let i = 0; i < ids.length; i += size)
    batches.push(ids.slice(i, i + size));
  const base = normalize({ resource, profile, filters }) as Record<
    string,
    unknown
  >;
  const queries = useQueries({
    queries: batches.map((batch) => ({
      queryKey: [...scope, "resolve", base, batch],
      enabled: ready,
      staleTime: SEARCH_STALE_TIMES.search,
      retry: false,
      queryFn: async ({ signal }: { signal: AbortSignal }) =>
        (
          await request<{ data: SearchHit<R>[] }>(
            "/api/v1/search/resolve",
            accountSlug,
            signal,
            { ...base, ids: batch },
          )
        ).data,
    })),
  });
  const records = new Map<string, SearchHit<R>>();
  for (const query of queries)
    for (const hit of query.data ?? []) records.set(hit.id, hit);
  const confirmed =
    ready &&
    queries.every(
      (query) =>
        query.isSuccess && !query.isFetching && !query.isPlaceholderData,
    );
  return {
    records,
    confirmed,
    missing: confirmed ? ids.filter((id) => !records.has(id)) : [],
    isFetching: queries.some((query) => query.isFetching),
    isError: queries.some((query) => query.isError),
    retry: () => {
      for (const query of queries) if (query.isError) void query.refetch();
    },
  };
}

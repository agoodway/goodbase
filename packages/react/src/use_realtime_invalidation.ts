import {
  ApiError,
  type InvalidationStatus,
  type InvalidationTarget,
  subscribeInvalidations,
} from "@agoodway/goodbase-api-client";
import { invalidateResource } from "@agoodway/goodbase-api-client/operation-options";
import {
  type QueryClient,
  type QueryKey,
  hashKey,
  matchQuery,
  useQueryClient,
} from "@tanstack/react-query";
import { useCallback, useEffect, useState } from "react";
import { useAuth } from "./auth";
import { useRealtimeEnabled, useSocket } from "./realtime";

interface Batch {
  users: number;
  timer?: ReturnType<typeof setTimeout>;
}
const batches = new WeakMap<QueryClient, Map<string, Batch>>();

export function bindPrefix(client: QueryClient, queryKey: QueryKey) {
  const pool = batches.get(client) ?? new Map<string, Batch>();
  batches.set(client, pool);
  const id = hashKey(queryKey);
  const batch: Batch = pool.get(id) ?? { users: 0 };
  pool.set(id, batch);
  batch.users++;
  const flush = () => {
    batch.timer = undefined;
    if (batch.users) void invalidateResource(client, queryKey);
  };
  return {
    refresh() {
      if (!batch.timer) batch.timer = setTimeout(flush, 100);
    },
    release(purge = false) {
      if (--batch.users === 0) {
        pool.delete(id);
        clearTimeout(batch.timer);
        void client.cancelQueries({ queryKey });
      }
      if (purge) {
        void client.cancelQueries({ queryKey });
        client.removeQueries({ queryKey });
      }
    },
  };
}

export interface RealtimeInvalidationOptions extends InvalidationTarget {
  queryKeys: readonly QueryKey[];
  enabled?: boolean;
}
export function useRealtimeInvalidation({
  accountId,
  accountSlug,
  resource,
  queryKeys,
  enabled = true,
}: RealtimeInvalidationOptions) {
  const socket = useSocket();
  const client = useQueryClient();
  const { store, state } = useAuth();
  const active =
    useRealtimeEnabled() &&
    enabled &&
    state.status === "authenticated" &&
    state.scopes.includes("api:read");
  if (
    active &&
    (!queryKeys.length ||
      queryKeys.some(
        (k) =>
          k.length < 4 ||
          k[0] !== "account" ||
          !k[1] ||
          k[2] !== accountId ||
          !k[3],
      ))
  )
    throw new Error("Expected account/session/id/resource prefixes");
  const keys = hashKey(queryKeys);
  const [attempt, setAttempt] = useState(0);
  const retry = useCallback(() => setAttempt((n) => n + 1), []);
  const identity = hashKey([
    accountId,
    accountSlug,
    resource,
    keys,
    attempt,
    active,
  ]);
  const [result, setResult] = useState<{
    identity: string;
    status: InvalidationStatus;
    error?: unknown;
  }>();
  useEffect(() => {
    if (!active) return;
    const selectors = JSON.parse(keys) as QueryKey[];
    const prefixes = selectors.map((k) => bindPrefix(client, k));
    let disposed = false;
    const refresh = () => {
      if (!disposed) for (const p of prefixes) p.refresh();
    };
    const visible = () => {
      if (
        typeof document === "undefined" ||
        document.visibilityState !== "hidden"
      )
        refresh();
    };
    const poll = setInterval(visible, 60000 + Math.random() * 10000);
    globalThis.addEventListener?.("focus", visible);
    globalThis.addEventListener?.("online", visible);
    const cache = client.getQueryCache();
    const watch = cache.subscribe((event) => {
      if (disposed || event.type !== "updated" || event.action.type !== "error")
        return;
      const q = event.query;
      if (!selectors.some((queryKey) => matchQuery({ queryKey }, q))) return;
      const { error } = event.action;
      const status = (error as { status?: number } | null)?.status;
      if (error instanceof ApiError && error.refreshRetryable) return;
      if (status === 401 && store.getState().refreshRetryable) return;
      if (status === 404)
        client.removeQueries({ queryKey: q.queryKey, exact: true });
      if (status === 401 || status === 403) {
        setResult({ identity, status: "denied", error: status });
        stop();
        release(true);
      }
    });
    const release = (purge: boolean) => {
      if (disposed) return;
      disposed = true;
      watch();
      clearInterval(poll);
      globalThis.removeEventListener?.("focus", visible);
      globalThis.removeEventListener?.("online", visible);
      for (const p of prefixes) p.release(purge);
    };
    let stop: () => void;
    try {
      stop = subscribeInvalidations(
        socket,
        { accountId, accountSlug, resource },
        {
          onInvalidate: refresh,
          onStatus(status, error) {
            if (disposed) return;
            setResult({ identity, status, error });
          },
          onDenied: () => release(true),
        },
      );
    } catch (error) {
      release(false);
      throw error;
    }
    return () => {
      stop();
      release(false);
    };
  }, [
    active,
    accountId,
    accountSlug,
    resource,
    client,
    keys,
    socket,
    store,
    identity,
  ]);
  const current = result?.identity === identity ? result : undefined;
  return {
    status: active ? (current?.status ?? "joining") : "idle",
    error: current?.error,
    retry,
  } as const;
}

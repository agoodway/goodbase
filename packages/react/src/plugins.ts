import {
  type GoodBaseWebApiV1PluginControllerIndexResponse,
  type GoodBaseWebApiV1PluginControllerReadResponse,
  type GoodBaseWebApiV1PluginControllerRunData,
  accountHeaders,
  goodBaseWebApiV1PluginControllerIndex,
  goodBaseWebApiV1PluginControllerRead,
  goodBaseWebApiV1PluginControllerRun,
  parseApiError,
} from "@agoodway/goodbase-api-client";
import {
  focusManager,
  matchQuery,
  useQuery,
  useQueryClient,
} from "@tanstack/react-query";
import {
  type ComponentType,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from "react";
import { useAccount } from "./account";
import { useAuth } from "./auth";

type Plugin = GoodBaseWebApiV1PluginControllerIndexResponse["data"][number];
type Operation = Plugin["operations"][number];
type Input = GoodBaseWebApiV1PluginControllerRunData["body"]["input"];

export interface PluginPage {
  pluginId: string;
  generation: string;
  key: string;
  label: string;
  order: number;
  read: Operation;
  actions: Operation[];
}

export interface PluginPageProps {
  accountSlug: string;
  page: PluginPage;
  data: GoodBaseWebApiV1PluginControllerReadResponse["data"];
  pending: boolean;
  run: (operation: string, input: Input) => Promise<void>;
}

interface PluginPageRegistration {
  pluginId: string;
  key: string;
  component: ComponentType<PluginPageProps>;
}

export function createPluginPageRegistry(
  entries: readonly PluginPageRegistration[],
) {
  const pages = new Map<string, ComponentType<PluginPageProps>>();
  for (const { pluginId, key, component } of entries) {
    const id = `${pluginId}/${key}`;
    if (!identifier(pluginId) || !identifier(key))
      throw new Error(`Invalid plugin page ${id}`);
    if (pages.has(id)) throw new Error(`Duplicate plugin page ${id}`);
    pages.set(id, component);
  }
  return (page: PluginPage) => pages.get(`${page.pluginId}/${page.key}`);
}

function identifier(id: string) {
  return (
    typeof id === "string" &&
    id.length <= 128 &&
    /^[a-z][a-z0-9_-]*(?:\.[a-z][a-z0-9_-]*)*$/.test(id)
  );
}

function supported(fields: Operation["input"]) {
  return (
    fields &&
    !Array.isArray(fields) &&
    typeof fields === "object" &&
    Object.entries(fields).every(
      ([name, type]) =>
        identifier(name) && ["boolean", "integer", "string"].includes(type),
    )
  );
}

function pagesFor(plugin: Plugin): PluginPage[] {
  if (
    !identifier(plugin.id) ||
    !plugin.generation ||
    typeof plugin.generation !== "string"
  )
    return [];
  const operations = plugin.operations.filter(
    (op) => identifier(op.id) && supported(op.input) && supported(op.output),
  );
  return plugin.pages.flatMap((page) => {
    const read = operations.find(
      (op) => op.id === page.read && op.kind === "read",
    );
    if (
      !read ||
      !plugin.reads.includes(read.id) ||
      Object.keys(read.input).length ||
      !identifier(page.key) ||
      typeof page.label !== "string" ||
      !page.label.trim() ||
      !Number.isInteger(page.order)
    )
      return [];
    const actions = operations.filter(
      (op) =>
        op.kind === "write" &&
        plugin.actions.includes(op.id) &&
        page.actions.includes(op.id),
    );
    return [
      {
        pluginId: plugin.id,
        generation: plugin.generation,
        key: page.key,
        label: page.label,
        order: page.order,
        read,
        actions,
      },
    ];
  });
}

const options = {
  networkMode: "always" as const,
  retry: false,
  gcTime: 0,
  staleTime: 0,
  placeholderData: undefined,
};

export function usePluginDiscovery(navigationKey: string) {
  const { store, config, state } = useAuth();
  const { account, accountSlug } = useAccount();
  const identity = store.getIdentityVersion();
  const scope = useMemo(
    () =>
      [
        "plugins",
        config.goodbaseUrl,
        identity,
        account?.id,
        accountSlug,
        navigationKey,
      ] as const,
    [config.goodbaseUrl, identity, account?.id, accountSlug, navigationKey],
  );
  const client = useQueryClient();
  useLayoutEffect(
    () =>
      client.getQueryCache().subscribe((event) => {
        if (
          event.type === "updated" &&
          event.action.type === "invalidate" &&
          matchQuery({ queryKey: scope }, event.query) &&
          event.query.state.fetchStatus !== "idle"
        ) {
          void event.query.cancel({ revert: true });
        }
      }),
    [client, scope],
  );
  useLayoutEffect(
    () =>
      focusManager.subscribe((focused) => {
        if (focused)
          void client.cancelQueries({
            queryKey: [...scope, "discovery"],
            predicate: (query) => query.state.data === undefined,
          });
      }),
    [client, scope],
  );
  const enabled =
    state.status === "authenticated" && account?.slug === accountSlug;
  const query = useQuery({
    ...options,
    queryKey: [...scope, "discovery"],
    enabled,
    refetchOnWindowFocus: true,
    queryFn: async ({ signal }) => {
      const { data } = await goodBaseWebApiV1PluginControllerIndex({
        headers: accountHeaders(accountSlug),
        signal,
        cache: "no-store",
        throwOnError: true,
      });
      return data.data
        .flatMap(pagesFor)
        .sort(
          (a, b) =>
            a.order - b.order ||
            a.pluginId.localeCompare(b.pluginId) ||
            a.key.localeCompare(b.key),
        );
    },
  });
  return {
    scope,
    accountSlug,
    pages: enabled && query.isSuccess ? query.data : [],
    pending: query.isPending,
    refresh: query.refetch,
  };
}

type Discovery = ReturnType<typeof usePluginDiscovery>;
export type PluginActionOutcome =
  | "pending"
  | "completed"
  | "invalid"
  | "unconfirmed"
  | "unavailable";

function unavailable(error: unknown) {
  return [403, 404, 409].includes(parseApiError(error).status);
}

export function usePluginPage(discovery: Discovery, page: PluginPage) {
  const [reload, setReload] = useState(0);
  const [refreshing, setRefreshing] = useState(false);
  const { scope, accountSlug, refresh } = discovery;
  const { pluginId, generation, read } = page;
  const readKey = useMemo(
    () => [...scope, "read", pluginId, page.key, read.id, {}, generation],
    [scope, pluginId, page.key, read.id, generation],
  );
  const headers = accountHeaders(accountSlug);
  const details = useQuery({
    ...options,
    queryKey: [...readKey, reload],
    enabled: !refreshing,
    refetchOnWindowFocus: false,
    queryFn: async ({ signal }) => {
      const { data } = await goodBaseWebApiV1PluginControllerRead({
        headers,
        path: { id: pluginId, operation: read.id },
        signal,
        cache: "no-store",
        throwOnError: true,
      }).catch((error) => {
        if (!signal.aborted && unavailable(error)) void refresh();
        throw error;
      });
      signal.throwIfAborted();
      if (data.generation !== generation) {
        void refresh();
        throw new Error("Plugin changed");
      }
      return data.data;
    },
  });

  const mounted = useRef(false);
  const active = useRef<AbortController | null>(null);
  const [outcome, setOutcome] = useState<PluginActionOutcome>();
  const client = useQueryClient();
  useLayoutEffect(() => {
    mounted.current = true;
    function clear() {
      active.current?.abort();
      active.current = null;
      setOutcome(undefined);
      setRefreshing(false);
    }
    const unsubscribe = client.getQueryCache().subscribe((event) => {
      if (
        event.type === "updated" &&
        event.action.type === "invalidate" &&
        (matchQuery({ queryKey: [...scope, "discovery"] }, event.query) ||
          matchQuery({ queryKey: readKey }, event.query))
      )
        clear();
    });
    return () => {
      mounted.current = false;
      unsubscribe();
      clear();
    };
  }, [client, scope, readKey]);

  async function run(
    operation: string,
    input: Input,
    onResult?: (result: PluginActionOutcome) => void,
  ) {
    if (
      !mounted.current ||
      active.current ||
      !details.isSuccess ||
      !page.actions.some((op) => op.id === operation)
    )
      return;
    const controller = new AbortController();
    active.current = controller;
    const { signal } = controller;
    setOutcome("pending");
    let result: PluginActionOutcome;
    try {
      const { data } = await goodBaseWebApiV1PluginControllerRun({
        headers,
        path: { id: pluginId, operation },
        body: { generation, input },
        signal,
        throwOnError: true,
      });
      result = data.generation === generation ? "completed" : "unavailable";
    } catch (error) {
      result = unavailable(error)
        ? "unavailable"
        : parseApiError(error).status === 422
          ? "invalid"
          : "unconfirmed";
    }
    if (signal.aborted) return;
    onResult?.(result);
    if (result === "invalid") await refresh();
    else await reloadPage();
    if (!signal.aborted) {
      active.current = null;
      setOutcome(result);
    }
  }

  async function reloadPage() {
    if (!active.current) setOutcome(undefined);
    setRefreshing(true);
    setReload((n) => n + 1);
    const latest = await refresh();
    if (
      latest.isSuccess &&
      latest.data.some(
        (p) =>
          p.pluginId === pluginId &&
          p.key === page.key &&
          p.read.id === read.id &&
          p.generation === generation,
      )
    )
      setRefreshing(false);
  }
  return { details, run, outcome, reloadPage };
}

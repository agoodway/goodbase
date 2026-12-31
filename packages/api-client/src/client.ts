import { ApiError, isRefreshRejected, parseApiError } from "./errors";
import { noAccountRoutes } from "./generated/account-scope.gen";
import { type Client, createClient, createConfig } from "./generated/client";
import { client as defaultClient } from "./generated/client.gen";
import type { ClientOptions } from "./generated/types.gen";
import { normalizeBaseUrl } from "./oauth";

export const ACCOUNT_HEADER = "X-Goodbase-Account";

// Plugin SDKs register their user_scoped / superadmin / public routes here so
// the host's authenticated transport omits X-Goodbase-Account on those calls.
const registeredNoAccountRoutes: Array<readonly [string, RegExp]> = [];

export function registerNoAccountRoutes(
  routes: ReadonlyArray<readonly [string, RegExp]>,
): void {
  for (const [verb, pattern] of routes) {
    const normalized = verb.toUpperCase();
    const exists = registeredNoAccountRoutes.some(
      ([existingVerb, existingPattern]) =>
        existingVerb === normalized &&
        existingPattern.source === pattern.source &&
        existingPattern.flags === pattern.flags,
    );
    if (!exists) {
      registeredNoAccountRoutes.push([normalized, pattern]);
    }
  }
}

export function clearRegisteredNoAccountRoutes(): void {
  registeredNoAccountRoutes.length = 0;
}

// The SDK reads the body asynchronously, possibly after another request has recovered.
const interruptedRefreshes = new WeakSet<Response>();

export interface GoodBaseClientConfig {
  baseUrl: string;
  getAccessToken: () => string | null;
  /** Prevent retrying an earlier identity’s request after account credentials change. */
  getIdentityVersion?: () => number;
  /**
   * Return true while the token is a service account key. The key belongs to one
   * account and the API refuses `X-Goodbase-Account` with it, so no request
   * sends the header.
   */
  isServiceAccountKey?: () => boolean;
  getAccountSlug?: () => string | null;
  /**
   * Exact paths, prefixes ending in / or /*, or regular expressions
   * for additional API paths that must not receive the default `X-Goodbase-Account`
   * header (for example, downstream `user_scoped` or `superadmin` endpoints).
   */
  userScopedPaths?: Iterable<string | RegExp>;
  headers?: Record<string, string> | (() => Record<string, string>);
  credentials?: RequestCredentials;
  requestInterceptors?: readonly ((
    request: Request,
  ) => Request | Promise<Request>)[];
  responseInterceptors?: readonly ((
    response: Response,
    request: Request,
  ) => Response | Promise<Response>)[];
  /**
   * Custom predicate deciding whether a request pathname should receive the
   * default `X-Goodbase-Account` header.
   */
  isAccountScopedPath?: (pathname: string) => boolean;
  /**
   * Called on a 401 response to rotate tokens. Returns the new access token
   * on success, or `null` for an expired session. Throw on network failure
   * to return the original 401 without expiring the session.
   */
  refreshAccessToken?: () => Promise<string | null>;
  /**
   * Called once when a 401 refresh attempt fails and the session should be cleared.
   */
  onAuthExpired?: () => void;
  /**
   * Optional underlying Fetch implementation (useful for tests).
   */
  fetch?: typeof globalThis.fetch;
}

/**
 * Returns the account selection header object for passing into generated SDK
 * calls and `@tanstack/react-query` option factories so TanStack Query keys
 * remain isolated per account.
 */
export function accountHeaders(accountSlug: string): {
  readonly "X-Goodbase-Account": string;
} {
  return { [ACCOUNT_HEADER]: accountSlug };
}

function createAccountScopedMatcher(
  config: GoodBaseClientConfig,
): (pathname: string, method: string) => boolean {
  if (config.isAccountScopedPath) {
    return config.isAccountScopedPath;
  }
  const prefix = normalizeBaseUrl(
    new URL(config.baseUrl, "https://example.invalid").pathname,
  );
  const extraPaths = Array.from(config.userScopedPaths ?? [], (path) =>
    typeof path === "string" ? path : new RegExp(path),
  );
  const userScoped = (pathname: string) =>
    extraPaths.some((path) => {
      if (typeof path !== "string") {
        path.lastIndex = 0;
        return path.test(pathname);
      }
      if (path.endsWith("*")) return pathname.startsWith(path.slice(0, -1));
      return path.endsWith("/") ? pathname.startsWith(path) : path === pathname;
    });
  return (pathname, method) => {
    const path = pathname.startsWith(`${prefix}/api/v1/`)
      ? pathname.slice(prefix.length)
      : pathname;
    return (
      path.startsWith("/api/v1/") &&
      // The spec endpoint isn't itself an OpenAPI operation.
      path !== "/api/v1/openapi" &&
      !noAccountRoutes.some(
        ([verb, pattern]) => verb === method && pattern.test(path),
      ) &&
      !registeredNoAccountRoutes.some(
        ([verb, pattern]) => verb === method && pattern.test(path),
      ) &&
      !userScoped(path) &&
      (path === pathname || !userScoped(pathname))
    );
  };
}

// Pass operation policy through fetch's init dictionary, never as wire headers.
type OperationInit = RequestInit & {
  goodbase?: { account: boolean; action: boolean };
};

export function operationFetch(
  send: typeof fetch,
  goodbase: OperationInit["goodbase"],
) {
  return ((input, init) => {
    const options: OperationInit = { ...init, goodbase };
    return send(input, options);
  }) as typeof fetch;
}

/**
 * Creates a Fetch wrapper that injects Bearer auth and `X-Goodbase-Account`
 * headers and performs single-flight 401 token refresh + one-time retry.
 */
export function createAuthFetch(
  config: GoodBaseClientConfig,
): typeof globalThis.fetch {
  const baseFetch = config.fetch ?? globalThis.fetch;
  const isAccountScopedPath = createAccountScopedMatcher(config);
  const refreshes = new Map<
    number | undefined,
    Promise<string | null | undefined>
  >();

  const runSingleFlightRefresh = (identity: number | undefined) => {
    const pending = refreshes.get(identity);
    if (pending) return pending;
    const refresh = config.refreshAccessToken;
    if (!refresh) return null;
    const next = Promise.resolve()
      .then(async () => {
        if (identity !== config.getIdentityVersion?.()) return null;
        let token: string | null;
        try {
          token = await refresh();
        } catch (error) {
          if (!isRefreshRejected(error)) return undefined;
          token = null;
        }
        if (
          !token &&
          (identity === config.getIdentityVersion?.() ||
            !config.getAccessToken())
        )
          config.onAuthExpired?.();
        return token;
      })
      .finally(() => refreshes.delete(identity));
    refreshes.set(identity, next);
    return next;
  };

  const authFetch = async (
    input: RequestInfo | URL,
    init?: OperationInit,
  ): Promise<Response> => {
    const identity = config.getIdentityVersion?.();
    const serviceAccountKey = config.isServiceAccountKey?.();
    const initialToken = config.getAccessToken();
    const accountSlug = config.getAccountSlug?.() ?? null;

    const request = new Request(input, {
      ...init,
      ...(config.credentials && { credentials: config.credentials }),
    });
    const explicitOnly =
      init?.goodbase?.action ||
      (request.method === "POST" &&
        /\/api\/v1\/(?:search\/(?:retrieve|similar)|plugins\/[^/]+\/actions\/[^/]+)\/?$/.test(
          new URL(request.url).pathname,
        ));
    const retrySource =
      config.refreshAccessToken && !explicitOnly ? request.clone() : null;

    const send = async (
      request: Request,
      token: string | null,
      retry = false,
    ) => {
      const headers = request.headers;
      const defaults =
        typeof config.headers === "function"
          ? config.headers()
          : config.headers;
      for (const [name, value] of Object.entries(defaults ?? {})) {
        if (!headers.has(name)) headers.set(name, value);
      }
      if (token && (retry || !headers.has("authorization")))
        headers.set("Authorization", `Bearer ${token}`);
      if (
        accountSlug &&
        !headers.has(ACCOUNT_HEADER) &&
        (init?.goodbase?.account ??
          isAccountScopedPath(new URL(request.url).pathname, request.method))
      ) {
        headers.set(ACCOUNT_HEADER, accountSlug);
      }
      if (serviceAccountKey || init?.goodbase?.account === false)
        headers.delete(ACCOUNT_HEADER);
      let outbound = request;
      for (const intercept of config.requestInterceptors ?? [])
        outbound = await intercept(outbound);
      let response = await baseFetch(
        explicitOnly ? new Request(outbound, { redirect: "error" }) : outbound,
      );
      for (const intercept of config.responseInterceptors ?? [])
        response = await intercept(response, outbound);
      return response;
    };
    const response = await send(request, initialToken);

    if (
      response.status !== 401 ||
      !config.refreshAccessToken ||
      identity !== config.getIdentityVersion?.()
    ) {
      return response;
    }

    const currentToken = config.getAccessToken();
    if (!currentToken) {
      return response;
    }

    const nextToken =
      initialToken && currentToken !== initialToken
        ? currentToken
        : await runSingleFlightRefresh(identity);

    if (nextToken === undefined) interruptedRefreshes.add(response);
    if (
      !retrySource ||
      !nextToken ||
      identity !== config.getIdentityVersion?.()
    ) {
      return response;
    }

    return send(retrySource, nextToken, true);
  };

  return authFetch as typeof globalThis.fetch;
}

function normalizeClientError(error: unknown, response?: Response) {
  // Network failures, cancellations and unreadable bodies arrive as thrown
  // errors. Keep them as they are so callers can still recognize an AbortError.
  if (error instanceof Error) return error;
  const parsed = parseApiError(error, response?.status ?? 0);
  return response && interruptedRefreshes.has(response)
    ? new ApiError({ ...parsed, refreshRetryable: true })
    : parsed;
}

let defaultErrorInterceptorId: number | null = null;

/**
 * Configures the shared `@hey-api/openapi-ts` client singleton so all generated
 * SDK functions and `@tanstack/react-query` option factories share Bearer auth,
 * account headers, and single-flight 401 refresh.
 */
export function configureGoodBaseClient(config: GoodBaseClientConfig): Client {
  const authFetch = createAuthFetch(config);
  defaultClient.setConfig({
    baseUrl: normalizeBaseUrl(config.baseUrl),
    fetch: authFetch,
  });
  if (
    defaultErrorInterceptorId === null ||
    !defaultClient.interceptors.error.exists(defaultErrorInterceptorId)
  ) {
    defaultErrorInterceptorId = defaultClient.interceptors.error.use(
      (error, response) => normalizeClientError(error, response),
    );
  }
  return defaultClient;
}

/**
 * Creates an isolated `@hey-api/openapi-ts` client instance (useful for tests
 * or multi-server tools).
 */
export function createGoodBaseClient(config: GoodBaseClientConfig): Client {
  const authFetch = createAuthFetch(config);
  const instance = createClient(
    createConfig<ClientOptions>({
      baseUrl: normalizeBaseUrl(config.baseUrl),
      fetch: authFetch,
    }),
  );
  instance.interceptors.error.use((error, response) =>
    normalizeClientError(error, response),
  );
  return instance;
}

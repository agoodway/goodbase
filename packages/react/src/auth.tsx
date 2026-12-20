import {
  ApiError,
  type AuthConfig,
  type AuthState,
  type AuthStore,
  type GoodBaseClientConfig,
  type OAuthOptions,
  configureGoodBaseClient,
} from "@agoodway/goodbase-api-client";
import type { QueryClient } from "@tanstack/react-query";
import {
  type ReactNode,
  createContext,
  useContext,
  useEffect,
  useRef,
  useSyncExternalStore,
} from "react";

export interface AuthContextValue {
  store: AuthStore;
  state: AuthState;
  config: AuthConfig;
  startLogin: (returnTo?: string | null) => Promise<void>;
  handleCallback: (
    params: URLSearchParams,
  ) => Promise<{ returnTo: string | null }>;
  logout: () => Promise<void>;
}

const AuthContext = createContext<AuthContextValue | null>(null);
const HYDRATION_RETRY_DELAYS = [1000, 2000, 4000];

export interface AuthProviderProps {
  store: AuthStore;
  config: AuthConfig;
  queryClient: QueryClient;
  onAuthExpired?: () => void;
  clientConfig?: Partial<GoodBaseClientConfig>;
  oauthOptions?: OAuthOptions;
  navigate?: (url: string) => void;
  children: ReactNode;
}

export function AuthProvider({
  store,
  config,
  queryClient,
  onAuthExpired,
  children,
  clientConfig,
  oauthOptions,
  navigate,
}: AuthProviderProps) {
  const state = useSyncExternalStore(
    (listener) => store.subscribe(listener),
    () => store.getState(),
    () => store.getState(),
  );

  const onAuthExpiredRef = useRef(onAuthExpired);
  onAuthExpiredRef.current = onAuthExpired;

  const configuredRef = useRef<{
    clientConfig?: Partial<GoodBaseClientConfig>;
    baseUrl: string;
    store: AuthStore;
    queryClient: QueryClient;
  } | null>(null);

  if (
    !configuredRef.current ||
    configuredRef.current.clientConfig !== clientConfig ||
    configuredRef.current.baseUrl !== config.goodbaseUrl ||
    configuredRef.current.store !== store ||
    configuredRef.current.queryClient !== queryClient
  ) {
    configuredRef.current = {
      clientConfig,
      baseUrl: config.goodbaseUrl,
      store,
      queryClient,
    };
    configureGoodBaseClient({
      baseUrl: config.goodbaseUrl,
      isServiceAccountKey: () => store.isServiceAccountKey(),
      getAccessToken: () => store.getAccessToken(),
      getIdentityVersion: () => store.getIdentityVersion(),
      refreshAccessToken: () => store.refreshAccessToken(),
      ...clientConfig,
      onAuthExpired: () => {
        const current = store.getState();
        if (current.status === "unauthenticated" && !current.error) return;
        if (current.status !== "unauthenticated")
          store.clearSession(
            "Your session expired. Sign in again to continue.",
          );
        void queryClient.cancelQueries();
        queryClient.clear();
        clientConfig?.onAuthExpired?.();
        onAuthExpiredRef.current?.();
      },
    });
  }

  useEffect(() => {
    const browser = globalThis.window;
    const retry = () => {
      if (store.getState().refreshRetryable) void store.hydrate();
    };
    browser?.addEventListener("online", retry);
    browser?.addEventListener("focus", retry);
    let timer: ReturnType<typeof setTimeout> | undefined;
    let attempts = 0;
    let previous = store.getIdentityVersion();
    let retryable = store.getState().refreshRetryable;
    const unsubscribe = store.subscribe((next) => {
      clearTimeout(timer);
      if (next.status === "loading" && next.refreshRetryable) {
        const delay = HYDRATION_RETRY_DELAYS[attempts];
        if (delay !== undefined) {
          timer = setTimeout(() => {
            attempts++;
            retry();
          }, delay);
        }
      } else attempts = 0;

      const current = store.getIdentityVersion();
      if (current !== previous) queryClient.clear();
      else if (
        retryable &&
        !next.refreshRetryable &&
        next.status === "authenticated"
      ) {
        const active = queryClient.getQueryCache().findAll({ type: "active" });
        for (const query of active) {
          const retryRead = (error: unknown) => {
            if (!(error instanceof ApiError && error.refreshRetryable)) return;
            if (
              store.getIdentityVersion() !== current ||
              store.getState().refreshRetryable
            )
              return;
            void queryClient.refetchQueries({
              type: "active",
              queryKey: query.queryKey,
              exact: true,
              fetchStatus: "idle",
              predicate: (q) => q.state.error === error,
            });
          };
          if (query.state.fetchStatus === "fetching")
            void query.promise?.catch(retryRead);
          else retryRead(query.state.error);
        }
      }
      previous = current;
      retryable = next.refreshRetryable;
    });
    void store.hydrate();
    return () => {
      clearTimeout(timer);
      browser?.removeEventListener("online", retry);
      browser?.removeEventListener("focus", retry);
      unsubscribe();
    };
  }, [store, queryClient]);

  const value: AuthContextValue = {
    store,
    state,
    config,
    startLogin: async (returnTo) => {
      const url = await store.startLogin(returnTo, oauthOptions);
      if (navigate) navigate(url);
      else window.location.assign(url);
    },
    handleCallback: (params) => store.handleCallback(params),
    logout: async () => {
      void queryClient.cancelQueries();
      queryClient.clear();
      await store.logout();
    },
  };

  return (
    <AuthContext.Provider key={store.getIdentityVersion()} value={value}>
      {children}
    </AuthContext.Provider>
  );
}

export function useAuth(): AuthContextValue {
  const ctx = useContext(AuthContext);
  if (!ctx) {
    throw new Error("useAuth must be used inside AuthProvider");
  }
  return ctx;
}

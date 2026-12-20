import {
  type GoodBaseSocket,
  type GoodBaseSocketOptions,
  type SocketStatus,
  createGoodBaseSocket,
} from "@agoodway/goodbase-api-client";
import {
  type ReactNode,
  createContext,
  useContext,
  useEffect,
  useMemo,
  useSyncExternalStore,
} from "react";
import { useAuth } from "./auth";

interface RealtimeContextValue {
  socket: GoodBaseSocket;
  status: SocketStatus;
  enabled: boolean;
}

const RealtimeContext = createContext<RealtimeContextValue | null>(null);

export interface RealtimeProviderProps {
  socket?: GoodBaseSocket;
  socketOptions?: GoodBaseSocketOptions;
  enabled?: boolean;
  children: ReactNode;
}

export function RealtimeProvider({
  socket: socketProp,
  socketOptions,
  enabled = true,
  children,
}: RealtimeProviderProps) {
  const { config, state, store } = useAuth();

  const socket = useMemo(
    () =>
      socketProp ??
      createGoodBaseSocket({
        refreshAccessToken: () => store.refreshAccessToken(),
        ...socketOptions,
        baseUrl: socketOptions?.baseUrl ?? config.goodbaseUrl,
      }),
    [config.goodbaseUrl, socketProp, socketOptions, store],
  );

  const status = useSyncExternalStore(
    (listener) => socket.onStatusChange(listener),
    () => socket.getStatus(),
    () => socket.getStatus(),
  );

  const isAuthenticated =
    state.status === "authenticated" &&
    Boolean(state.accessToken) &&
    state.scopes.includes("api:read");

  useEffect(() => {
    if (enabled && isAuthenticated) {
      const identity = store.getIdentityVersion();
      const unsubscribe = socket.onStatusChange((next, credentialRejected) => {
        if (
          next === "auth_error" &&
          credentialRejected &&
          identity === store.getIdentityVersion()
        )
          store.clearSession();
      });
      if (!state.refreshRetryable)
        void socket.connect(() => Boolean(store.getState().refreshRetryable));
      return unsubscribe;
    }
    socket.disconnect();
  }, [enabled, isAuthenticated, socket, store, state.refreshRetryable]);

  useEffect(() => {
    return () => {
      socket.disconnect();
    };
  }, [socket]);

  const value = useMemo(
    () => ({ socket, status, enabled }),
    [socket, status, enabled],
  );

  return (
    <RealtimeContext.Provider value={value}>
      {children}
    </RealtimeContext.Provider>
  );
}

export function useSocket(): GoodBaseSocket {
  const ctx = useContext(RealtimeContext);
  if (!ctx) {
    throw new Error("useSocket must be used inside RealtimeProvider");
  }
  return ctx.socket;
}

export function useSocketStatus(): SocketStatus {
  const ctx = useContext(RealtimeContext);
  if (!ctx) {
    throw new Error("useSocketStatus must be used inside RealtimeProvider");
  }
  return ctx.status;
}

export function useRealtimeEnabled() {
  return useContext(RealtimeContext)?.enabled ?? false;
}

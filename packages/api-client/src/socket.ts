import { type Channel, Socket, type SocketConnectOption } from "phoenix";
import { ApiError } from "./errors";
import type { Client } from "./generated/client";
import { client as defaultClient } from "./generated/client.gen";
import { goodBaseWebApiV1SocketTokenControllerCreate } from "./generated/sdk.gen";
import { normalizeBaseUrl } from "./oauth";

export type SocketStatus =
  | "idle"
  | "connecting"
  | "open"
  | "error"
  | "closed"
  | "auth_error";

export type SocketStatusListener = (
  status: SocketStatus,
  credentialRejected?: boolean,
) => void;

export interface PhoenixSocketLike {
  connect(): void;
  disconnect(callback?: () => void, code?: number, reason?: string): void;
  channel(topic: string, params?: object): Channel;
  isConnected?(): boolean;
  onOpen(callback: () => void): string;
  onClose(callback: (event: unknown) => void): string;
  onError(callback: (event: unknown) => void): string;
}

export type SocketFactory = (
  endPoint: string,
  opts: Partial<SocketConnectOption>,
) => PhoenixSocketLike;

export interface GoodBaseSocketOptions {
  baseUrl?: string;
  socketPath?: string;
  params?: Record<string, unknown> | (() => Record<string, unknown>);
  transport?: SocketConnectOption["transport"];
  logger?: SocketConnectOption["logger"];
  heartbeatIntervalMs?: number;
  refreshAccessToken?: () => Promise<string | null>;
  onAuthError?: (reason: unknown) => void;
  /**
   * Optional Hey API client instance used to call `POST /api/v1/socket_token`.
   * Defaults to the shared configured client.
   */
  client?: Client;
  /**
   * Optional override for minting a 60s handshake token (useful for tests).
   */
  fetchSocketToken?: () => Promise<string>;
  /**
   * Optional custom Phoenix Socket factory (useful for tests).
   */
  socketFactory?: SocketFactory;
  /**
   * Backoff schedule in milliseconds between token-refreshed reconnect attempts.
   */
  reconnectAfterMs?: (attempt: number) => number;
  /**
   * Optional error callback invoked when minting a socket token fails.
   */
  onTokenError?: (error: unknown) => void;
}

const DEFAULT_RECONNECT_STEPS = [1_000, 2_000, 5_000, 10_000];
// Keep Phoenix's internal timer dormant; GoodBaseSocket manages reconnects
// so every reconnect mints a fresh 60s Phoenix.Token first.
const DISABLED_PHOENIX_RECONNECT_MS = 24 * 60 * 60 * 1_000;

/**
 * Derives the Goodbase ApiSocket WebSocket endpoint from an HTTP(S) base URL.
 */
export function toWebSocketUrl(
  baseUrl: string,
  path = "/api/v1/socket",
): string {
  const url = new URL(normalizeBaseUrl(baseUrl));
  url.protocol = url.protocol === "https:" ? "wss:" : "ws:";
  url.pathname = `${url.pathname.replace(/\/+$/, "")}/${path.replace(/^\/+/, "")}`;
  url.search = "";
  url.hash = "";
  return url.toString();
}

function isAuthError(error: unknown): boolean {
  if (error === "unauthorized" || error === 401 || error === 403) return true;
  if (!error || typeof error !== "object") return false;
  const { status, code, reason, message } = error as {
    status?: unknown;
    code?: unknown;
    reason?: unknown;
    message?: unknown;
  };
  return [status, code, reason, message].some(
    (value) =>
      value === 401 ||
      value === 403 ||
      value === "unauthorized" ||
      value === "401" ||
      value === "403",
  );
}

export class GoodBaseSocket {
  private generation = 0;
  private authRetry = false;
  private recovering = false;
  private readonly socket: PhoenixSocketLike;
  private readonly fetchSocketToken: () => Promise<string>;
  private readonly reconnectAfterMs: (attempt: number) => number;
  private readonly onTokenError?: (error: unknown) => void;

  private currentToken: string | null = null;
  private status: SocketStatus = "idle";
  private desiredConnected = false;
  private isRefreshRetryable?: () => boolean;
  private reconnectAttempts = 0;
  private reconnectTimer: ReturnType<typeof setTimeout> | null = null;
  private connectInFlight: Promise<void> | null = null;
  private readonly listeners = new Set<SocketStatusListener>();

  constructor(private readonly options: GoodBaseSocketOptions) {
    const baseUrl =
      options.baseUrl ?? (options.client ?? defaultClient).getConfig().baseUrl;
    if (!baseUrl) throw new Error("A socket base URL is required");
    const wsUrl = toWebSocketUrl(baseUrl, options.socketPath);
    this.onTokenError = options.onTokenError;
    this.reconnectAfterMs =
      options.reconnectAfterMs ??
      ((attempt) => {
        const ceiling = DEFAULT_RECONNECT_STEPS[attempt - 1] ?? 10_000;
        return Math.round(ceiling * (0.5 + Math.random() / 2));
      });

    this.fetchSocketToken =
      options.fetchSocketToken ??
      (async () => {
        const { data } = await goodBaseWebApiV1SocketTokenControllerCreate({
          client: options.client,
          throwOnError: true,
        });
        return data.data.token;
      });

    const factory: SocketFactory =
      options.socketFactory ?? ((endPoint, opts) => new Socket(endPoint, opts));

    this.socket = factory(wsUrl, {
      transport: options.transport,
      logger: options.logger,
      heartbeatIntervalMs: options.heartbeatIntervalMs,
      params: () => ({
        ...(typeof options.params === "function"
          ? options.params()
          : options.params),
        ...(this.currentToken ? { token: this.currentToken } : {}),
      }),
      reconnectAfterMs: () => DISABLED_PHOENIX_RECONNECT_MS,
    });

    this.socket.onOpen(() => {
      if (!this.desiredConnected || this.recovering) return;
      this.authRetry = false;
      this.reconnectAttempts = 0;
      this.clearReconnectTimer();
      this.setStatus("open");
    });

    this.socket.onError((event) => {
      if (this.recovering) return;
      if (isAuthError(event)) {
        void this.recoverAuth(event);
        return;
      }
      if (!this.desiredConnected) {
        return;
      }
      this.setStatus("error");
      this.scheduleTokenRefreshedReconnect();
    });

    this.socket.onClose((event) => {
      if (this.recovering || !this.desiredConnected) return;
      if (isAuthError(event)) {
        void this.recoverAuth(event);
        return;
      }
      this.setStatus("connecting");
      this.scheduleTokenRefreshedReconnect();
    });
  }

  getStatus(): SocketStatus {
    return this.status;
  }

  onStatusChange(listener: SocketStatusListener): () => void {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  }

  /**
   * Returns a `phoenix` Channel bound to this socket. Channels remain registered
   * on the underlying `Socket` and rejoin automatically across reconnects.
   */
  channel(topic: string, params: Record<string, unknown> = {}): Channel {
    const channel = this.socket.channel(topic, params);
    // Phoenix reuses the join push across automatic rejoins.
    if (channel.join) {
      const join = channel.join.bind(channel);
      let retried = false;
      channel.join = (timeout) =>
        join(timeout)
          .receive("ok", () => {
            retried = false;
          })
          .receive("error", (reason: unknown) => {
            if (isAuthError(reason)) {
              void this.recoverAuth(reason, retried);
              retried = true;
            }
          });
    }
    return channel;
  }

  /**
   * Mints a fresh 60s handshake token via `POST /api/v1/socket_token` and opens
   * the Phoenix WebSocket connection. When the SDK returns the original 401
   * after a temporary refresh failure, pause until the caller reconnects.
   */
  async connect(isRefreshRetryable = this.isRefreshRetryable): Promise<void> {
    this.isRefreshRetryable = isRefreshRetryable;
    if (this.recovering) return;
    if (!this.desiredConnected) this.authRetry = false;
    this.desiredConnected = true;
    this.clearReconnectTimer();

    if (this.status === "open" || this.socket.isConnected?.()) {
      return;
    }

    if (this.connectInFlight) {
      return this.connectInFlight;
    }

    this.setStatus("connecting");

    const generation = this.generation;
    this.connectInFlight = (async () => {
      try {
        const token = await this.fetchSocketToken();
        if (!this.desiredConnected || generation !== this.generation) {
          return;
        }
        this.currentToken = token;
        this.socket.connect();
      } catch (error) {
        if (generation !== this.generation) return;
        this.onTokenError?.(error);
        if (error instanceof ApiError && error.refreshRetryable) {
          this.setStatus("error");
          if (this.isRefreshRetryable?.()) this.desiredConnected = false;
          else this.scheduleTokenRefreshedReconnect();
          return;
        }
        if (isAuthError(error)) {
          const unauthorized =
            error === 401 || (error as { status?: number }).status === 401;
          await this.recoverAuth(
            error,
            !unauthorized || this.sdkAlreadyRetried(error),
            unauthorized,
          );
          return;
        }
        if (this.desiredConnected) {
          this.setStatus("error");
          this.scheduleTokenRefreshedReconnect();
        }
      } finally {
        if (generation === this.generation) this.connectInFlight = null;
      }
    })();

    return this.connectInFlight;
  }

  /**
   * Disconnects the WebSocket, clears the handshake token from memory, and
   * cancels any scheduled reconnect attempts.
   */
  disconnect(): void {
    this.generation++;
    this.authRetry = false;
    this.recovering = false;
    this.connectInFlight = null;
    this.desiredConnected = false;
    this.isRefreshRetryable = undefined;
    this.currentToken = null;
    this.reconnectAttempts = 0;
    this.clearReconnectTimer();
    this.socket.disconnect(undefined, 1000, "client_disconnect");
    this.setStatus("closed");
  }

  private sdkAlreadyRetried(error: unknown) {
    return (
      !this.options.fetchSocketToken &&
      (error as { status?: number }).status === 401
    );
  }

  private async recoverAuth(
    reason: unknown,
    alreadyRetried = false,
    credentialRejected = false,
  ) {
    if (!this.desiredConnected || this.recovering) return;
    const generation = this.generation;
    this.recovering = true;
    this.clearReconnectTimer();
    this.socket.disconnect(undefined, 1000, "auth_rejected");
    this.currentToken = null;
    let retry = !alreadyRetried && !this.authRetry;
    if (retry && credentialRejected && this.options.refreshAccessToken) {
      try {
        retry = Boolean(await this.options.refreshAccessToken());
      } catch {
        retry = false;
      }
    }
    if (generation !== this.generation) return;
    this.recovering = false;
    if (!retry) {
      this.desiredConnected = false;
      if (credentialRejected && this.isRefreshRetryable?.()) {
        this.setStatus("error");
        return;
      }
      this.setStatus("auth_error", credentialRejected);
      this.options.onAuthError?.(reason);
      return;
    }
    this.authRetry = true;
    this.connectInFlight = null;
    this.setStatus("connecting");
    await this.connect();
  }

  private scheduleTokenRefreshedReconnect(): void {
    if (!this.desiredConnected || this.reconnectTimer !== null) {
      return;
    }

    this.armReconnectTimer();
    this.socket.disconnect(undefined, 1000, "token_refresh_reconnect");
  }

  private armReconnectTimer() {
    this.reconnectAttempts += 1;
    const delay = this.reconnectAfterMs(this.reconnectAttempts);

    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = null;
      if (!this.desiredConnected) {
        return;
      }
      void this.connect();
    }, delay);
  }

  private clearReconnectTimer(): void {
    if (this.reconnectTimer !== null) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }
  }

  private setStatus(next: SocketStatus, credentialRejected = false): void {
    if (this.status === next) {
      return;
    }
    this.status = next;
    for (const listener of this.listeners) {
      listener(next, credentialRejected);
    }
  }
}

export function createGoodBaseSocket(
  options: GoodBaseSocketOptions,
): GoodBaseSocket {
  return new GoodBaseSocket(options);
}

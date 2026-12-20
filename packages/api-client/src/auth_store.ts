import { ApiError, isRefreshRejected, parseApiError } from "./errors";
import {
  type OAuthOptions,
  type OAuthTokenResponse,
  buildAuthorizeUrl,
  exchangeCode,
  generatePkcePair,
  generateState,
  normalizeBaseUrl,
  refreshToken,
  revokeToken,
} from "./oauth";

function sameScopes(previous: string[], next: string[]) {
  const granted = new Set(previous);
  return (
    granted.size === new Set(next).size && next.every((s) => granted.has(s))
  );
}

export interface AuthConfig {
  goodbaseUrl: string;
  oauthClientId: string;
  oauthScopes: string;
  redirectUri: string;
  resource?: string | null;
}

export type AuthStatus = "loading" | "authenticated" | "unauthenticated";

export interface AuthState {
  status: AuthStatus;
  accessToken: string | null;
  expiresAt: number | null;
  scopes: string[];
  error: string | null;
  /** The last rotation failed temporarily. Call hydrate() to retry. */
  refreshRetryable?: boolean;
}

export interface StorageLike {
  getItem(key: string): string | null;
  setItem(key: string, value: string): void;
  removeItem(key: string): void;
}

export interface AsyncStorageLike {
  getItem(key: string): Promise<string | null>;
  setItem(key: string, value: string): Promise<void>;
  removeItem(key: string): Promise<void>;
}

interface PkceTransaction {
  resource?: string | null;
  state: string;
  verifier: string;
  returnTo: string | null;
}

export interface AuthStoreOptions {
  storage?: StorageLike | AsyncStorageLike | null;
  keyPrefix?: string;
  onTokenRefreshed?: (tokens: OAuthTokenResponse) => void;
  onLogout?: (reason: string | null) => void;
  crossTabSync?: boolean;
  refreshSkewMs?: number;
}

export interface AuthStoreDeps extends AuthStoreOptions {
  config: AuthConfig;
  fetch?: typeof globalThis.fetch;
  now?: () => number;
}

const OAUTH_ERROR_MESSAGES: Record<string, string> = {
  access_denied: "Access was denied. Sign in again to grant access.",
  invalid_request: "The sign-in request was invalid. Please try again.",
  unauthorized_client:
    "This application is not authorized to sign in. Contact an administrator.",
  unsupported_response_type:
    "The authorization server rejected the sign-in method.",
  invalid_scope: "Requested permissions were rejected by the server.",
  server_error:
    "The authorization server encountered an error. Please try again.",
  temporarily_unavailable:
    "The authorization server is temporarily unavailable. Please try again.",
  login_required: "Please sign in to continue.",
  session_expired: "Your session expired. Sign in again to continue.",
};

/**
 * Maps an OAuth error code to a client-owned user-facing message without
 * reflecting arbitrary query text.
 */
export function mapOAuthErrorMessage(code: string | null | undefined): string {
  if (!code) {
    return "Sign in could not be completed. Please try again.";
  }
  return (
    OAUTH_ERROR_MESSAGES[code] ??
    "Sign in could not be completed. Please try again."
  );
}

function getBrowserSessionStorage(): StorageLike | null {
  if (typeof window === "undefined") return null;
  try {
    return window.sessionStorage;
  } catch {
    return null;
  }
}

function hasControlChars(value: string): boolean {
  for (let i = 0; i < value.length; i += 1) {
    const code = value.charCodeAt(i);
    if (code <= 0x1f || code === 0x7f) {
      return true;
    }
  }
  return false;
}

export function sanitizeReturnTo(
  value: string | null | undefined,
): string | null {
  if (
    !value ||
    !value.startsWith("/") ||
    value.startsWith("//") ||
    value.includes("\\") ||
    hasControlChars(value)
  ) {
    return null;
  }

  try {
    const parsed = new URL(value, "https://goodbase.invalid");
    if (parsed.origin !== "https://goodbase.invalid") {
      return null;
    }
    return `${parsed.pathname}${parsed.search}${parsed.hash}`;
  } catch {
    return null;
  }
}

function refreshDelay(
  lifetimeSeconds: number,
  remainingMs: number,
  skew: number,
) {
  return Math.max(lifetimeSeconds * 500, remainingMs - Math.max(0, skew));
}

function storedSession(value: string | null | undefined) {
  if (value?.startsWith("gb-session:")) {
    try {
      const { id, token } = JSON.parse(value.slice("gb-session:".length));
      if (typeof id === "string" && typeof token === "string")
        return { id, token };
    } catch {
      return { id: undefined, token: null };
    }
    return { id: undefined, token: null };
  }
  return { id: undefined, token: value };
}

interface SessionOwner {
  id: string | undefined;
  token: string | null | undefined;
}

function sameSession(owner: SessionOwner, current: SessionOwner) {
  return (
    owner.id === current.id && (!!owner.id || owner.token === current.token)
  );
}

export class AuthStore {
  private readonly config: AuthConfig;
  private readonly storage: StorageLike | AsyncStorageLike | null;
  private readonly refreshKey: string;
  private readonly pkceKey: string;
  private refreshTimer?: ReturnType<typeof setTimeout>;
  private apiKeyKind?: "service_account" | "admin";
  private sessionId?: string;
  private legacyRefresh?: string;
  private resource?: string | null;
  private pendingWrite?: Promise<void>;
  private initialRead?: string | Promise<string | null>;
  private channel?: BroadcastChannel;
  private readonly fetchFn?: typeof globalThis.fetch;
  private readonly now: () => number;

  private state: AuthState;
  private listeners = new Set<(state: AuthState) => void>();

  private refreshPromise: Promise<string | null | ApiError> | null = null;
  private sessionGeneration = 0;
  private identityVersion = 0;

  /** Changes on identity replacement or a change in the authorized scope set. */
  getIdentityVersion(): number {
    return this.identityVersion;
  }

  constructor(private readonly deps: AuthStoreDeps) {
    this.config = deps.config;
    this.storage =
      deps.storage === undefined ? getBrowserSessionStorage() : deps.storage;
    this.fetchFn = deps.fetch;
    this.now = deps.now ?? (() => Date.now());

    const prefix = deps.keyPrefix ?? "goodbase";
    this.refreshKey = `${prefix}:oauth:refresh_token`;
    this.pkceKey = `${prefix}:oauth:pkce`;
    this.resource = deps.config.resource;
    if (
      deps.crossTabSync &&
      typeof window !== "undefined" &&
      window.BroadcastChannel
    ) {
      this.channel = new window.BroadcastChannel(
        `${prefix}:oauth:${deps.config.oauthClientId}`,
      );
      this.channel.onmessage = ({ data }) => {
        if (data === "logout") this.reset(null, false);
        else if (data === "login") void this.observeLogin();
      };
    }
    const initial = this.storage?.getItem(this.refreshKey);
    this.initialRead =
      initial instanceof Promise
        ? initial.catch(() => null)
        : (initial ?? undefined);
    const hasRefreshToken = Boolean(initial);
    this.state = {
      status: hasRefreshToken ? "loading" : "unauthenticated",
      accessToken: null,
      expiresAt: null,
      scopes: [],
      error: null,
    };
  }

  private async readSharedSession() {
    try {
      return storedSession(await this.storage?.getItem(this.refreshKey));
    } catch {
      return { id: undefined, token: null };
    }
  }

  private async observeLogin() {
    if (this.apiKeyKind) return;
    if (this.state.status === "unauthenticated") {
      await this.hydrate();
      return;
    }
    const generation = this.sessionGeneration;
    const stored = await this.readSharedSession();
    if (
      generation === this.sessionGeneration &&
      stored.id &&
      stored.id !== this.sessionId
    )
      this.detachSession(null);
  }

  isServiceAccountKey() {
    return this.apiKeyKind === "service_account";
  }

  getState(): AuthState {
    return this.state;
  }

  getAccessToken(): string | null {
    return this.state.accessToken;
  }

  subscribe(listener: (state: AuthState) => void): () => void {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  }

  /**
   * Generates a PKCE S256 transaction, persists verifier + state in storage,
   * and returns the authorization URL to navigate to.
   */
  async startLogin(
    returnTo?: string | null,
    options: OAuthOptions = {},
  ): Promise<string> {
    this.sessionGeneration += 1;
    this.refreshPromise = null;
    clearTimeout(this.refreshTimer);
    await this.queueStorageWrite(() =>
      this.storage?.removeItem(this.refreshKey),
    );

    const [{ verifier, challenge }, state] = await Promise.all([
      generatePkcePair(),
      Promise.resolve(generateState()),
    ]);

    const tx: PkceTransaction = {
      state,
      verifier,
      returnTo: sanitizeReturnTo(returnTo),
      resource:
        options.resource === undefined
          ? this.config.resource
          : options.resource,
    };
    await this.storage?.setItem(this.pkceKey, JSON.stringify(tx));

    return buildAuthorizeUrl({
      baseUrl: this.config.goodbaseUrl,
      clientId: this.config.oauthClientId,
      redirectUri: this.config.redirectUri,
      scope: this.config.oauthScopes,
      state,
      codeChallenge: challenge,
      resource: tx.resource,
      extraParams: options.extraParams,
    });
  }

  /**
   * Validates OAuth callback parameters (including state and RFC 9207 `iss`),
   * exchanges the authorization code for tokens, and clears the PKCE transaction.
   */
  async handleCallback(
    params: URLSearchParams,
  ): Promise<{ returnTo: string | null }> {
    const generation = this.sessionGeneration;
    const oauthError = params.get("error");
    const state = params.get("state");

    if (oauthError) {
      const rawTx = (await this.storage?.getItem(this.pkceKey)) ?? null;
      let txState: string | null = null;
      if (rawTx) {
        try {
          const parsed = JSON.parse(rawTx) as Partial<PkceTransaction>;
          txState = typeof parsed.state === "string" ? parsed.state : null;
        } catch {
          txState = null;
        }
      }

      if (!state || !txState || txState !== state) {
        throw new Error("State mismatch in OAuth callback. Sign in aborted.");
      }

      await this.storage?.removeItem(this.pkceKey);
      const message = mapOAuthErrorMessage(oauthError);
      this.clearSession(message);
      throw new Error(message);
    }

    const code = params.get("code");
    const iss = params.get("iss");

    const rawTx = (await this.storage?.getItem(this.pkceKey)) ?? null;
    await this.storage?.removeItem(this.pkceKey);

    if (!code || !state) {
      throw new Error("Missing authorization code or state parameter.");
    }

    if (!rawTx) {
      throw new Error(
        "Missing PKCE login session. Please start sign in again from this browser tab.",
      );
    }

    let tx: PkceTransaction;
    try {
      tx = JSON.parse(rawTx) as PkceTransaction;
    } catch {
      throw new Error("Corrupted PKCE login session. Please sign in again.");
    }

    if (tx.state !== state) {
      throw new Error("State mismatch in OAuth callback. Sign in aborted.");
    }

    const expectedIssuer = normalizeBaseUrl(this.config.goodbaseUrl);
    if (!iss || normalizeBaseUrl(iss) !== expectedIssuer) {
      throw new Error(
        `Issuer mismatch in OAuth callback (expected ${expectedIssuer}).`,
      );
    }

    const tokens = await exchangeCode({
      resource: tx.resource,
      baseUrl: this.config.goodbaseUrl,
      clientId: this.config.oauthClientId,
      redirectUri: this.config.redirectUri,
      code,
      codeVerifier: tx.verifier,
      fetch: this.fetchFn,
    });

    if (generation !== this.sessionGeneration)
      throw new Error("Login was cancelled.");
    this.resource = tx.resource;
    await this.setTokens(tokens);
    return { returnTo: sanitizeReturnTo(tx.returnTo) };
  }

  async hydrate(): Promise<AuthState> {
    await this.restoreSession();
    return this.state;
  }

  async restoreSession(): Promise<boolean> {
    if (this.state.status === "authenticated" && !this.state.refreshRetryable)
      return true;
    return typeof (await this.rotate()) === "string";
  }

  async setTokens(tokens: OAuthTokenResponse): Promise<void> {
    await this.applyTokenResponse(tokens, false);
    this.channel?.postMessage("login");
  }

  /** Service account and admin API keys are held only in memory. */
  async setApiKey(
    key: string | null,
    kind: "service_account" | "admin" = "service_account",
  ): Promise<void> {
    if (!key) {
      this.clearSession();
      await this.pendingWrite;
      return;
    }
    this.sessionGeneration++;
    if (this.state.status === "authenticated") this.identityVersion++;
    this.apiKeyKind = kind;
    this.legacyRefresh = undefined;
    this.sessionId = undefined;
    this.refreshPromise = null;
    clearTimeout(this.refreshTimer);
    this.setState({
      status: "authenticated",
      accessToken: key,
      expiresAt: null,
      scopes: [],
      error: null,
    });
    await this.queueStorageWrite(() =>
      this.storage?.removeItem(this.refreshKey),
    );
  }

  /**
   * Returns null for an expired or missing session. Temporary failures reject
   * with ApiError so a 401 handler can distinguish them from expiry.
   */
  async refreshAccessToken(): Promise<string | null> {
    const result = await this.rotate();
    if (result instanceof ApiError) throw result;
    return result;
  }

  private async rotate(): Promise<string | null | ApiError> {
    if (this.refreshPromise) {
      return this.refreshPromise;
    }

    if (this.apiKeyKind) return null;
    const generation = this.sessionGeneration;
    const run = async () => {
      if (this.pendingWrite) await this.pendingWrite;
      const locks =
        this.deps.crossTabSync && this.deps.storage
          ? globalThis.navigator?.locks
          : undefined;
      const active =
        this.state.status === "authenticated" ||
        (locks && this.state.refreshRetryable)
          ? { id: this.sessionId, token: this.legacyRefresh }
          : undefined;
      if (!locks?.request) return this.rotateStored(generation, active);

      // A queued tab knows the session, but only the lock holder knows its latest token.
      const owner =
        active ??
        storedSession(
          await (this.initialRead ?? this.storage?.getItem(this.refreshKey)),
        );
      return locks.request(`goodbase:${this.refreshKey}`, () =>
        this.rotateStored(generation, owner),
      );
    };
    const inFlight = run()
      .catch(() => {
        if (generation !== this.sessionGeneration) {
          return this.state.accessToken;
        }
        this.detachSession(mapOAuthErrorMessage("session_expired"));
        return null;
      })
      .finally(() => {
        if (this.refreshPromise === inFlight) {
          this.refreshPromise = null;
        }
      });

    if (generation === this.sessionGeneration) this.refreshPromise = inFlight;
    return inFlight;
  }

  private async rotateStored(generation: number, owner?: SessionOwner) {
    if (generation !== this.sessionGeneration) return null;
    const read =
      !owner && this.initialRead instanceof Promise
        ? this.initialRead
        : this.storage?.getItem(this.refreshKey);
    const session = storedSession(typeof read === "string" ? read : await read);
    if (generation !== this.sessionGeneration) return this.state.accessToken;
    this.initialRead = undefined;

    if (!session.token) {
      if (this.sessionId || this.legacyRefresh) this.detachSession(null);
      else if (this.state.status === "authenticated")
        this.detachSession(mapOAuthErrorMessage("session_expired"));
      else this.setUnauthenticated(null);
      return null;
    }
    if (owner && !sameSession(owner, session)) {
      this.detachSession(null);
      return null;
    }
    this.sessionId = session.id;
    if (!session.id) this.legacyRefresh = session.token;
    const tokens = await refreshToken({
      baseUrl: this.config.goodbaseUrl,
      clientId: this.config.oauthClientId,
      refreshToken: session.token,
      resource: this.resource,
      fetch: this.fetchFn,
    }).catch((error) => parseApiError(error));
    if (generation !== this.sessionGeneration) return this.state.accessToken;
    if (this.storage && (session.id || this.deps.storage)) {
      const current = await this.readSharedSession();
      if (generation !== this.sessionGeneration) return this.state.accessToken;
      if (!sameSession(session, current)) {
        this.detachSession(null);
        return null;
      }
    }
    if (tokens instanceof ApiError) {
      if (!isRefreshRejected(tokens)) {
        this.setState({ ...this.state, refreshRetryable: true });
        return tokens;
      }
      this.clearSession(mapOAuthErrorMessage("session_expired"));
      await this.pendingWrite;
      return null;
    }
    await this.applyTokenResponse(tokens, true);
    if (this.state.accessToken === tokens.access_token)
      this.deps.onTokenRefreshed?.(tokens);
    return this.state.accessToken;
  }

  /**
   * Clears memory immediately and queues deletion of persisted credentials.
   */
  clearSession(errorMessage: string | null = null): void {
    this.reset(errorMessage, true);
  }

  private detachSession(reason: string | null) {
    this.initialRead = undefined;
    this.sessionId = undefined;
    this.legacyRefresh = undefined;
    const active = this.state.status !== "unauthenticated";
    if (active) this.identityVersion++;
    this.sessionGeneration++;
    this.apiKeyKind = undefined;
    this.refreshPromise = null;
    clearTimeout(this.refreshTimer);
    this.setUnauthenticated(reason);
    if (active) this.deps.onLogout?.(reason);
  }

  private reset(reason: string | null, broadcast: boolean) {
    this.detachSession(reason);
    this.queueStorageWrite(() => this.storage?.removeItem(this.refreshKey));
    this.queueStorageWrite(() => this.storage?.removeItem(this.pkceKey));
    if (broadcast) this.channel?.postMessage("logout");
  }

  async logout(): Promise<void> {
    const access = this.state.accessToken;
    const apiKey = this.apiKeyKind;
    const initial = this.initialRead;
    const active = { id: this.sessionId, token: this.legacyRefresh };
    this.detachSession(null);
    const generation = this.sessionGeneration;
    if (this.pendingWrite) await this.pendingWrite;
    const owner = initial ? storedSession(await initial) : active;
    const current = await this.readSharedSession();
    const ownsSession = sameSession(owner, current);
    const refresh = ownsSession ? current.token : null;
    if (
      generation === this.sessionGeneration &&
      (ownsSession || !current.token)
    ) {
      this.queueStorageWrite(() => this.storage?.removeItem(this.refreshKey));
      this.queueStorageWrite(() => this.storage?.removeItem(this.pkceKey));
      this.channel?.postMessage("logout");
      await this.pendingWrite;
    }
    const token = refresh ?? access;
    if (token && !apiKey) {
      try {
        await revokeToken({
          baseUrl: this.config.goodbaseUrl,
          clientId: this.config.oauthClientId,
          token,
          tokenTypeHint: refresh ? "refresh_token" : "access_token",
          fetch: this.fetchFn,
        });
      } catch {}
    }
  }

  /** Release background work without signing out. */
  dispose() {
    clearTimeout(this.refreshTimer);
    this.channel?.close();
    this.channel = undefined;
  }

  private queueStorageWrite(operation: () => void | Promise<void>) {
    this.initialRead = undefined;
    const result = this.pendingWrite
      ? this.pendingWrite.then(operation, operation)
      : operation();
    if (result && typeof result.then === "function") {
      this.pendingWrite = result;
      const done = () => {
        if (this.pendingWrite === result) this.pendingWrite = undefined;
      };
      result.then(done, done);
    }
    return result;
  }

  private async applyTokenResponse(
    tokens: OAuthTokenResponse,
    rotating: boolean,
  ): Promise<void> {
    this.sessionGeneration += 1;
    this.apiKeyKind = undefined;
    if (!rotating) {
      if (this.state.status === "authenticated") this.identityVersion++;
      this.refreshPromise = null;
    }
    clearTimeout(this.refreshTimer);
    const token = this.storage ? tokens.refresh_token : undefined;
    if (!rotating)
      this.sessionId =
        token && this.deps.crossTabSync ? crypto.randomUUID() : undefined;
    if (!rotating || token)
      this.legacyRefresh = this.sessionId ? undefined : token;
    if (token) {
      const value = this.sessionId
        ? `gb-session:${JSON.stringify({ id: this.sessionId, token })}`
        : token;
      this.queueStorageWrite(() =>
        this.storage?.setItem(this.refreshKey, value),
      );
    } else if (!rotating)
      this.queueStorageWrite(() => this.storage?.removeItem(this.refreshKey));

    const expiresAt =
      typeof tokens.expires_in === "number"
        ? this.now() + tokens.expires_in * 1000
        : null;
    const activeRotation = rotating && this.state.status === "authenticated";
    const scopes =
      tokens.scope == null && activeRotation
        ? this.state.scopes
        : (tokens.scope ?? this.config.oauthScopes)
            .split(/\s+/)
            .filter(Boolean);
    if (activeRotation && !sameScopes(this.state.scopes, scopes)) {
      this.identityVersion++;
    }

    const skew = this.deps.refreshSkewMs;
    if (
      skew !== undefined &&
      expiresAt &&
      (token || rotating) &&
      tokens.expires_in > 0
    ) {
      const delay = refreshDelay(
        tokens.expires_in,
        expiresAt - this.now(),
        skew,
      );
      this.refreshTimer = setTimeout(() => void this.rotate(), delay);
    }
    this.setState({
      status: "authenticated",
      accessToken: tokens.access_token,
      expiresAt,
      scopes,
      error: null,
    });
    await this.pendingWrite;
  }

  private setUnauthenticated(error: string | null): void {
    this.setState({
      status: "unauthenticated",
      accessToken: null,
      expiresAt: null,
      scopes: [],
      error,
    });
  }

  private setState(next: AuthState): void {
    this.state = next;
    for (const listener of this.listeners) {
      listener(next);
    }
  }
}

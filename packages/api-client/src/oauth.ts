import { ApiError, parseApiError } from "./errors";

export interface PkcePair {
  verifier: string;
  challenge: string;
}

export interface OAuthTokenResponse {
  access_token: string;
  token_type: string;
  expires_in: number;
  refresh_token?: string;
  scope?: string;
}

export interface OAuthOptions {
  resource?: string | null;
  extraParams?: Record<string, string>;
}

export interface BuildAuthorizeUrlOptions extends OAuthOptions {
  baseUrl: string;
  clientId: string;
  redirectUri: string;
  scope: string;
  state: string;
  codeChallenge: string;
}

export interface ExchangeCodeOptions {
  resource?: string | null;
  baseUrl: string;
  clientId: string;
  redirectUri: string;
  code: string;
  codeVerifier: string;
  fetch?: typeof globalThis.fetch;
}

export interface RefreshTokenOptions {
  resource?: string | null;
  baseUrl: string;
  clientId: string;
  refreshToken: string;
  fetch?: typeof globalThis.fetch;
}

export interface RevokeTokenOptions {
  baseUrl: string;
  clientId: string;
  token: string;
  tokenTypeHint?: "access_token" | "refresh_token";
  fetch?: typeof globalThis.fetch;
}

export function normalizeBaseUrl(baseUrl: string): string {
  return baseUrl.replace(/\/+$/, "");
}

export function apiResourceUrl(baseUrl: string): string {
  return `${normalizeBaseUrl(baseUrl)}/api/v1`;
}

function bytesToBase64Url(bytes: Uint8Array): string {
  let binary = "";
  for (const byte of bytes) {
    binary += String.fromCharCode(byte);
  }
  return btoa(binary)
    .replace(/\+/g, "-")
    .replace(/\//g, "_")
    .replace(/=+$/, "");
}

function randomBase64Url(byteLength: number): string {
  const bytes = new Uint8Array(byteLength);
  crypto.getRandomValues(bytes);
  return bytesToBase64Url(bytes);
}

/**
 * Generates an RFC 7636 PKCE verifier (32 random bytes, base64url) and S256 challenge.
 */
export async function generatePkcePair(): Promise<PkcePair> {
  const verifier = randomBase64Url(32);
  const encoded = new TextEncoder().encode(verifier);
  const digest = await crypto.subtle.digest("SHA-256", encoded);
  const challenge = bytesToBase64Url(new Uint8Array(digest));
  return { verifier, challenge };
}

/**
 * Generates an opaque CSRF state parameter for the authorization redirect.
 */
export function generateState(): string {
  return randomBase64Url(24);
}

/**
 * Builds the Goodbase OAuth 2.1 authorization URL bound to `<baseUrl>/api/v1`.
 */
export function buildAuthorizeUrl(options: BuildAuthorizeUrlOptions): string {
  const base = normalizeBaseUrl(options.baseUrl);
  const url = new URL(`${base}/oauth/authorize`);
  url.searchParams.set("response_type", "code");
  url.searchParams.set("client_id", options.clientId);
  url.searchParams.set("redirect_uri", options.redirectUri);
  url.searchParams.set("scope", options.scope);
  url.searchParams.set("state", options.state);
  url.searchParams.set("code_challenge", options.codeChallenge);
  url.searchParams.set("code_challenge_method", "S256");
  if (options.resource !== null)
    url.searchParams.set("resource", options.resource ?? apiResourceUrl(base));
  for (const [key, value] of Object.entries(options.extraParams ?? {})) {
    if (key !== "resource" && !url.searchParams.has(key))
      url.searchParams.set(key, value);
  }
  return url.toString();
}

async function postTokenEndpoint(
  baseUrl: string,
  params: URLSearchParams,
  fetchFn: typeof globalThis.fetch = globalThis.fetch,
): Promise<OAuthTokenResponse> {
  const response = await fetchFn(`${normalizeBaseUrl(baseUrl)}/oauth/token`, {
    method: "POST",
    // A 401 names Basic authentication. On the same origin, a browser would
    // answer it with its own password prompt.
    credentials: "omit",
    headers: {
      "Content-Type": "application/x-www-form-urlencoded",
      Accept: "application/json",
    },
    body: params.toString(),
  });

  const payload = await response.json().catch(() => null);

  if (!response.ok) {
    throw parseApiError(payload, response.status);
  }

  if (
    typeof payload !== "object" ||
    payload === null ||
    typeof (payload as Record<string, unknown>).access_token !== "string"
  ) {
    throw new ApiError({
      status: response.status,
      detail: "Malformed token response from authorization server",
      fieldErrors: {},
    });
  }

  return payload as OAuthTokenResponse;
}

/**
 * Exchanges an OAuth 2.1 authorization code + PKCE verifier for tokens bound to `/api/v1`.
 */
export async function exchangeCode(
  options: ExchangeCodeOptions,
): Promise<OAuthTokenResponse> {
  const base = normalizeBaseUrl(options.baseUrl);
  const params = new URLSearchParams({
    grant_type: "authorization_code",
    client_id: options.clientId,
    redirect_uri: options.redirectUri,
    code: options.code,
    code_verifier: options.codeVerifier,
  });
  if (options.resource !== null)
    params.set("resource", options.resource ?? apiResourceUrl(base));
  return postTokenEndpoint(base, params, options.fetch);
}

/**
 * Rotates a refresh token into a fresh access + refresh token pair bound to `/api/v1`.
 */
export async function refreshToken(
  options: RefreshTokenOptions,
): Promise<OAuthTokenResponse> {
  const base = normalizeBaseUrl(options.baseUrl);
  const params = new URLSearchParams({
    grant_type: "refresh_token",
    client_id: options.clientId,
    refresh_token: options.refreshToken,
  });
  if (options.resource !== null)
    params.set("resource", options.resource ?? apiResourceUrl(base));
  return postTokenEndpoint(base, params, options.fetch);
}

/**
 * Revokes an access or refresh token via `POST /oauth/revoke` (RFC 7009).
 */
export async function revokeToken(options: RevokeTokenOptions): Promise<void> {
  const fetchFn = options.fetch ?? globalThis.fetch;
  const base = normalizeBaseUrl(options.baseUrl);
  const params = new URLSearchParams({
    client_id: options.clientId,
    token: options.token,
  });
  if (options.tokenTypeHint) {
    params.set("token_type_hint", options.tokenTypeHint);
  }

  const response = await fetchFn(`${base}/oauth/revoke`, {
    method: "POST",
    credentials: "omit",
    headers: {
      "Content-Type": "application/x-www-form-urlencoded",
      Accept: "application/json",
    },
    body: params.toString(),
  });

  if (!response.ok) {
    const payload = await response.json().catch(() => null);
    throw parseApiError(payload, response.status);
  }
}

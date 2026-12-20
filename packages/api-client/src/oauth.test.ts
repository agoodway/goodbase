import { describe, expect, test } from "bun:test";
import {
  apiResourceUrl,
  buildAuthorizeUrl,
  exchangeCode,
  generatePkcePair,
  generateState,
  refreshToken,
  revokeToken,
} from "./oauth";

describe("OAuth 2.1 PKCE helpers", () => {
  test("generatePkcePair produces valid base64url verifier and S256 challenge", async () => {
    const { verifier, challenge } = await generatePkcePair();
    expect(verifier).toMatch(/^[A-Za-z0-9_-]{43}$/);
    expect(challenge).toMatch(/^[A-Za-z0-9_-]{43}$/);
    expect(challenge).not.toBe(verifier);

    const digest = await crypto.subtle.digest(
      "SHA-256",
      new TextEncoder().encode(verifier),
    );
    const expected = Buffer.from(digest).toString("base64url");
    expect(challenge).toBe(expected);
  });

  test("generateState produces unique opaque base64url values", () => {
    const a = generateState();
    const b = generateState();
    expect(a).toMatch(/^[A-Za-z0-9_-]{32}$/);
    expect(a).not.toBe(b);
  });

  test("buildAuthorizeUrl binds resource to <baseUrl>/api/v1 with S256", () => {
    const url = new URL(
      buildAuthorizeUrl({
        baseUrl: "http://localhost:4000/",
        clientId: "22222222-2222-4222-8222-222222222222",
        redirectUri: "http://localhost:3000/auth/callback",
        scope: "api:read api:write",
        state: "state-123",
        codeChallenge: "challenge-abc",
      }),
    );

    expect(url.origin).toBe("http://localhost:4000");
    expect(url.pathname).toBe("/oauth/authorize");
    expect(url.searchParams.get("response_type")).toBe("code");
    expect(url.searchParams.get("client_id")).toBe(
      "22222222-2222-4222-8222-222222222222",
    );
    expect(url.searchParams.get("redirect_uri")).toBe(
      "http://localhost:3000/auth/callback",
    );
    expect(url.searchParams.get("scope")).toBe("api:read api:write");
    expect(url.searchParams.get("state")).toBe("state-123");
    expect(url.searchParams.get("code_challenge")).toBe("challenge-abc");
    expect(url.searchParams.get("code_challenge_method")).toBe("S256");
    expect(url.searchParams.get("resource")).toBe(
      apiResourceUrl("http://localhost:4000"),
    );
  });

  test("exchangeCode posts form-encoded code + verifier + resource", async () => {
    let capturedUrl = "";
    let capturedBody = "";
    const mockFetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
      capturedUrl = String(input);
      capturedBody = String(init?.body ?? "");
      return new Response(
        JSON.stringify({
          access_token: "at_123",
          refresh_token: "rt_456",
          token_type: "Bearer",
          expires_in: 3600,
          scope: "api:read api:write",
        }),
        { status: 200, headers: { "Content-Type": "application/json" } },
      );
    }) as typeof globalThis.fetch;

    const result = await exchangeCode({
      baseUrl: "http://localhost:4000",
      clientId: "cid",
      redirectUri: "http://localhost:3000/auth/callback",
      code: "auth-code",
      codeVerifier: "verifier-xyz",
      fetch: mockFetch,
    });

    expect(capturedUrl).toBe("http://localhost:4000/oauth/token");
    const params = new URLSearchParams(capturedBody);
    expect(params.get("grant_type")).toBe("authorization_code");
    expect(params.get("code")).toBe("auth-code");
    expect(params.get("code_verifier")).toBe("verifier-xyz");
    expect(params.get("resource")).toBe("http://localhost:4000/api/v1");
    expect(result.access_token).toBe("at_123");
    expect(result.refresh_token).toBe("rt_456");
  });

  test("a refused client never opens the browser's password prompt", async () => {
    const credentials: Array<RequestCredentials | undefined> = [];
    const fetch = (async (_input: RequestInfo | URL, init?: RequestInit) => {
      credentials.push(init?.credentials);
      return new Response(JSON.stringify({ error: "invalid_client" }), {
        status: 401,
        headers: { "WWW-Authenticate": 'Basic realm="oauth"' },
      });
    }) as typeof globalThis.fetch;
    const options = {
      baseUrl: "http://localhost:4000",
      clientId: "gone",
      refreshToken: "rt",
      token: "rt",
      fetch,
    };

    await expect(refreshToken(options)).rejects.toMatchObject({ status: 401 });
    await expect(revokeToken(options)).rejects.toMatchObject({ status: 401 });
    expect(credentials).toEqual(["omit", "omit"]);
  });

  test("refreshToken and revokeToken post expected parameters", async () => {
    const requests: Array<{ url: string; body: URLSearchParams }> = [];
    const mockFetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
      requests.push({
        url: String(input),
        body: new URLSearchParams(String(init?.body ?? "")),
      });
      return new Response(
        JSON.stringify({
          access_token: "at_new",
          refresh_token: "rt_new",
          token_type: "Bearer",
          expires_in: 3600,
        }),
        { status: 200, headers: { "Content-Type": "application/json" } },
      );
    }) as typeof globalThis.fetch;

    const refreshed = await refreshToken({
      baseUrl: "http://localhost:4000",
      clientId: "cid",
      refreshToken: "rt_old",
      fetch: mockFetch,
    });
    expect(refreshed.access_token).toBe("at_new");
    expect(requests[0]?.url).toBe("http://localhost:4000/oauth/token");
    expect(requests[0]?.body.get("grant_type")).toBe("refresh_token");
    expect(requests[0]?.body.get("resource")).toBe(
      "http://localhost:4000/api/v1",
    );

    await revokeToken({
      baseUrl: "http://localhost:4000",
      clientId: "cid",
      token: "rt_new",
      tokenTypeHint: "refresh_token",
      fetch: mockFetch,
    });
    expect(requests[1]?.url).toBe("http://localhost:4000/oauth/revoke");
    expect(requests[1]?.body.get("token")).toBe("rt_new");
    expect(requests[1]?.body.get("token_type_hint")).toBe("refresh_token");
  });
});

import { expect, test } from "bun:test";
import { AuthStore } from "./auth_store";

test("rotation preserves socket identity only across equivalent scopes", async () => {
  const storage = new Map<string, string>();
  const scopes = ["api:write api:read", "api:read", undefined, "api:write"];
  const tokens = {
    access_token: "access",
    refresh_token: "refresh",
    token_type: "Bearer",
    expires_in: 3600,
  };
  const store = new AuthStore({
    config: {
      goodbaseUrl: "https://example.test",
      oauthClientId: "client",
      oauthScopes: "api:read api:write",
      redirectUri: "https://example.test/callback",
    },
    storage: {
      getItem: (key) => storage.get(key) ?? null,
      setItem: (key, value) => {
        storage.set(key, value);
      },
      removeItem: (key) => {
        storage.delete(key);
      },
    },
    fetch: (async (_input: RequestInfo | URL) =>
      Response.json({ ...tokens, scope: scopes.shift() })) as typeof fetch,
  });
  await store.setTokens(tokens);
  const login = store.getIdentityVersion();
  for (const offset of [0, 1, 1, 2]) {
    expect(await store.refreshAccessToken()).toBe("access");
    expect(store.getIdentityVersion()).toBe(login + offset);
    if (offset === 1) expect(store.getState().scopes).toEqual(["api:read"]);
  }
  await store.setTokens(tokens);
  expect(store.getIdentityVersion()).toBe(login + 3);
});

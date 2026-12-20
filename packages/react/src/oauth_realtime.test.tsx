import { expect, test } from "bun:test";
import { AuthStore, createGoodBaseSocket } from "@agoodway/goodbase-api-client";
import { QueryClient } from "@tanstack/react-query";
import { Window } from "happy-dom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { AuthProvider } from "./auth";
import { RealtimeProvider } from "./realtime";

for (const [credential, status, expected] of [
  ["api:read", 401, 2],
  ["api:write", 403, 0],
  ["admin", 403, 0],
  ["service_account", 403, 0],
  ["api:read", 403, 1],
] as const) {
  test(`socket ${status} with ${credential} only clears rejected credentials`, async () => {
    const env = globalThis as Record<string, unknown>;
    const dom = new Window({ url: "http://localhost:3000/" });
    const previous = {
      window: env.window,
      document: env.document,
      IS_REACT_ACT_ENVIRONMENT: env.IS_REACT_ACT_ENVIRONMENT,
    };
    Object.assign(env, {
      window: dom,
      document: dom.document,
      IS_REACT_ACT_ENVIRONMENT: true,
    });
    const root = createRoot(
      dom.document.createElement("div") as unknown as HTMLDivElement,
    );
    try {
      const config = {
        goodbaseUrl: "http://localhost:4000",
        oauthClientId: "client",
        oauthScopes: "api:read",
        redirectUri: "http://localhost:3000/callback",
      };
      const store = new AuthStore({ config, storage: null });
      if (credential === "admin" || credential === "service_account")
        await store.setApiKey("key", credential);
      else
        await store.setTokens({
          access_token: "token",
          token_type: "Bearer",
          expires_in: 60,
          scope: credential,
        });
      const client = new QueryClient();
      client.setQueryData(["protected"], "private");
      let attempts = 0;
      const socket = createGoodBaseSocket({
        baseUrl: config.goodbaseUrl,
        fetchSocketToken: async () => {
          attempts++;
          throw Object.assign(new Error("unauthorized"), { status });
        },
      });
      await act(async () => {
        root.render(
          <AuthProvider store={store} config={config} queryClient={client}>
            <RealtimeProvider socket={socket}>
              <span />
            </RealtimeProvider>
          </AuthProvider>,
        );
      });
      expect(attempts).toBe(expected);
      expect(store.getState().status).toBe(
        status === 401 ? "unauthenticated" : "authenticated",
      );
      expect(client.getQueryData(["protected"])).toBe(
        status === 401 ? undefined : "private",
      );
    } finally {
      await act(async () => root.unmount());
      Object.assign(env, previous);
      await dom.close();
    }
  });
}

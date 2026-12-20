import { AuthStore } from "@agoodway/goodbase-api-client";
import {
  QueryClient,
  QueryClientProvider,
  useQuery,
} from "@tanstack/react-query";
import React from "react";
import { createRoot } from "react-dom/client";
import {
  AuthProvider,
  RealtimeProvider,
  useRealtimeInvalidation,
} from "../src";

window.mount = async ({ tokens, accounts }) => {
  const config = { goodbaseUrl: location.origin, oauthScopes: "api:read" };
  const store = new AuthStore({ config, storage: null });
  await store.setTokens(tokens);
  const client = new QueryClient();
  function Probe({ id, slug }) {
    const root = ["account", "test", id, "widgets"];
    const { status } = useRealtimeInvalidation({
      accountId: id,
      accountSlug: slug,
      resource: "widgets",
      queryKeys: [root],
    });
    const { data } = useQuery({
      queryKey: [...root, "visible"],
      enabled: status !== "denied",
      staleTime: Number.POSITIVE_INFINITY,
      queryFn: async ({ signal }) => {
        const response = await fetch(`/visible/${id}`, {
          signal,
          headers: { Authorization: `Bearer ${store.getAccessToken()}` },
        });
        if (!response.ok) throw new Error("Read failed");
        return response.json();
      },
    });
    return (
      <output>
        {status}/{data}
      </output>
    );
  }
  createRoot(document.body).render(
    <QueryClientProvider client={client}>
      <AuthProvider store={store} config={config} queryClient={client}>
        <RealtimeProvider>
          {accounts.map((a) => (
            <Probe key={a.id} {...a} />
          ))}
        </RealtimeProvider>
      </AuthProvider>
    </QueryClientProvider>,
  );
};

import { QueryClient, type QueryClientConfig } from "@tanstack/react-query";

/**
 * Creates a TanStack `QueryClient` configured with GoodBase API defaults:
 * 30s staleTime and no retries on 401/403/404 responses.
 */
export function createGoodBaseQueryClient(
  options: QueryClientConfig = {},
): QueryClient {
  return new QueryClient({
    ...options,
    defaultOptions: {
      ...options.defaultOptions,
      queries: {
        staleTime: 30_000,
        retry: (failureCount, error) => {
          const status =
            typeof error === "object" &&
            error !== null &&
            "status" in error &&
            typeof (error as { status: unknown }).status === "number"
              ? (error as { status: number }).status
              : 0;
          if (status === 401 || status === 403 || status === 404) {
            return false;
          }
          return failureCount < 1;
        },
        ...options.defaultOptions?.queries,
      },
    },
  });
}

import { invalidateResource } from "@agoodway/goodbase-api-client/operation-options";
import { type QueryKey, useQueryClient } from "@tanstack/react-query";
import { type UseChannelOptions, useChannel } from "./use_channel";

export function useChannelInvalidation(
  topic: string | null,
  eventToQueryKeys: Record<string, readonly QueryKey[]>,
  options?: UseChannelOptions,
) {
  const queryClient = useQueryClient();
  const handlers = Object.fromEntries(
    Object.entries(eventToQueryKeys).map(([event, keys]) => [
      event,
      () => {
        for (const queryKey of keys)
          void invalidateResource(queryClient, queryKey);
      },
    ]),
  );
  return useChannel(topic, handlers, options);
}

import { expect, test } from "bun:test";
import { QueryClient, QueryObserver } from "@tanstack/react-query";
import { bindPrefix } from "./use_realtime_invalidation";

test("bursts during an initial request get one trailing fetch and scoped stale markers", async () => {
  const client = new QueryClient();
  const root = ["account", "session", "a", "widgets"];
  const inactive = [...root, "inactive"];
  const other = ["account", "session", "b", "widgets"];
  client.setQueryData(inactive, 1);
  client.setQueryData(other, 2);
  const first = Promise.withResolvers<number>();
  const second = Promise.withResolvers<number>();
  const delayed = [first.promise, second.promise];
  let reads = 0;
  const observer = new QueryObserver(client, {
    queryKey: [...root, "active"],
    queryFn: () => delayed[reads++] ?? Promise.resolve(reads),
  });
  const stop = observer.subscribe(() => {});
  const a = bindPrefix(client, root);
  const b = bindPrefix(client, root);
  for (let i = 0; i < 8; i++) {
    a.refresh();
    b.refresh();
  }
  await Bun.sleep(150);
  expect(reads).toBe(1);
  expect(client.getQueryState(inactive)?.isInvalidated).toBe(true);
  expect(client.getQueryState(other)?.isInvalidated).toBe(false);
  first.resolve(1);
  await Bun.sleep(150);
  expect(reads).toBe(2);
  // A new event during that refresh must not cancel it or get lost.
  b.refresh();
  await Bun.sleep(150);
  expect(reads).toBe(2);
  second.resolve(2);
  await Bun.sleep(150);
  expect(observer.getCurrentResult().data).toBe(3);
  a.release();
  b.release(true);
  expect(client.getQueryData(inactive)).toBeUndefined();
  expect(client.getQueryData(other)).toBe(2);
  stop();
  client.clear();
});

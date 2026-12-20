import { expect, test } from "bun:test";
import type { Channel } from "phoenix";
import { subscribeInvalidations } from "./invalidations";
import type { SocketStatusListener } from "./socket";
const target = { accountId: "a", accountSlug: "acme", resource: "widgets" };
function setup() {
  let status: SocketStatusListener = () => {};
  const channels: Record<string, (value: unknown) => void>[] = [];
  let leaves = 0;
  const socket = {
    getStatus: () => "open" as const,
    onStatusChange(fn: SocketStatusListener) {
      status = fn;
      return () => {
        status = () => {};
      };
    },
    channel() {
      const events: Record<string, (value: unknown) => void> = {};
      channels.push(events);
      const ch = {
        on: (key: string, fn: (value: unknown) => void) => {
          events[key] = fn;
        },
        onError: (fn: (value: unknown) => void) => {
          events.failure = fn;
        },
        onClose: (fn: (value: unknown) => void) => {
          events.close = fn;
        },
        join: () => ch,
        receive: (key: string, fn: (value: unknown) => void) => {
          events[key] = fn;
          return ch;
        },
        leave: () => leaves++,
      };
      return ch as unknown as Channel;
    },
  };
  return {
    socket,
    channels,
    leaves: () => leaves,
    disconnect: () => status("closed"),
  };
}
test("sharing, fresh joins and obsolete callbacks", () => {
  const s = setup();
  let count = 0;
  const l = { onInvalidate: () => count++ };
  const a = subscribeInvalidations(s.socket, target, l);
  const first = s.channels[0];
  first?.ok?.({ v: 1 });
  const b = subscribeInvalidations(s.socket, target, l);
  expect(count).toBe(2);
  expect(() =>
    subscribeInvalidations(s.socket, { ...target, accountId: "other" }, l),
  ).toThrow();
  a();
  a();
  expect(s.leaves()).toBe(0);
  first?.ok?.({ v: 1 });
  expect(count).toBe(3);
  b();
  b();
  expect(s.leaves()).toBe(1);
  const stop = subscribeInvalidations(s.socket, target, l);
  first?.invalidate?.({ v: 1 });
  s.disconnect();
  s.channels[1]?.ok?.({ v: 1 });
  expect(count).toBe(3);
  stop();
});
test("normal close recreates a channel, denial stops retries", async () => {
  const s = setup();
  const states: string[] = [];
  const stop = subscribeInvalidations(s.socket, target, {
    onStatus: (v) => states.push(v),
    onInvalidate: () => {},
  });
  s.channels[0]?.close?.({});
  await Bun.sleep(550);
  expect(s.channels.length).toBe(2);
  s.channels[1]?.ok?.({ v: 1, unexpected: true });
  expect(states.at(-1)).toBe("recovering");
  s.channels[1]?.error?.({ reason: "not_found" });
  s.channels[1]?.close?.({});
  expect(states.at(-1)).toBe("denied");
  expect(s.leaves()).toBe(2);
  stop();
});

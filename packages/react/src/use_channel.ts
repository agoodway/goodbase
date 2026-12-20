import type { Channel } from "phoenix";
import { useEffect, useRef, useState } from "react";
import { useRealtimeEnabled, useSocket } from "./realtime";

export type ChannelJoinState = "idle" | "joining" | "joined" | "error";

export type ChannelEventHandlers = Record<string, (payload: unknown) => void>;

export interface UseChannelOptions {
  params?: Record<string, unknown>;
  enabled?: boolean;
  onJoin?: (response: unknown) => void;
}

export interface UseChannelResult {
  channel: Channel | null;
  joinState: ChannelJoinState;
  status: ChannelJoinState;
  error: unknown;
  push: <T = unknown>(
    event: string,
    payload: object,
    timeoutMs?: number,
  ) => Promise<T>;
}

/**
 * Joins a Phoenix Channel topic on the authenticated `GoodBaseSocket`,
 * subscribes to the given event handlers, and leaves cleanly on unmount
 * or topic change.
 *
 * Works both for built-in topics (`notifications:<slug>`) and downstream
 * `app:<name>:<subtopic>` channels registered via `:api_channels`.
 */
export function useChannel(
  topic: string | null,
  handlers: ChannelEventHandlers,
  options: UseChannelOptions = {},
): UseChannelResult {
  const socket = useSocket();
  const enabled = useRealtimeEnabled() && (options.enabled ?? true);
  const [error, setError] = useState<unknown>(null);
  const subscription = useRef<{
    channel: Channel;
    refs: Map<string, number>;
  } | null>(null);
  const [joinState, setJoinState] = useState<ChannelJoinState>("idle");
  const [channel, setChannel] = useState<Channel | null>(null);

  const handlersRef = useRef(handlers);
  handlersRef.current = handlers;

  const onJoinRef = useRef(options.onJoin);
  onJoinRef.current = options.onJoin;

  const paramsKey = JSON.stringify(options.params ?? {});

  useEffect(() => {
    setError(null);
    if (!topic || !enabled) {
      setChannel(null);
      setJoinState("idle");
      return;
    }

    const parsedParams = JSON.parse(paramsKey) as Record<string, unknown>;
    const ch = socket.channel(topic, parsedParams);
    setChannel(ch);
    setJoinState("joining");

    const refs = new Map<string, number>();
    subscription.current = { channel: ch, refs };
    let active = true;
    const reject = (reason: unknown) => {
      if (!active) return;
      setError(reason);
      setJoinState("error");
    };
    ch.join()
      .receive("ok", (response: unknown) => {
        if (!active) return;
        setJoinState("joined");
        setError(null);
        onJoinRef.current?.(response);
      })
      .receive("error", reject)
      .receive("timeout", () => reject(new Error("Channel join timed out")));
    return () => {
      active = false;
      subscription.current = null;
      for (const [name, ref] of refs) ch.off(name, ref);
      ch.leave();
    };
  }, [enabled, paramsKey, socket, topic]);

  useEffect(() => {
    if (!subscription.current) return;
    const { channel, refs } = subscription.current;
    for (const [event, ref] of refs) {
      if (!Object.hasOwn(handlersRef.current, event)) {
        channel.off(event, ref);
        refs.delete(event);
      }
    }
    for (const event of Object.keys(handlersRef.current)) {
      if (!refs.has(event))
        refs.set(
          event,
          channel.on(event, (payload) => {
            if (subscription.current?.refs === refs)
              handlersRef.current[event]?.(payload);
          }),
        );
    }
  });

  function push<T>(event: string, payload: object, timeoutMs?: number) {
    return new Promise<T>((resolve, reject) => {
      const active = subscription.current?.channel;
      if (!active || active !== channel || joinState !== "joined")
        return reject(new Error("Channel is not joined"));
      active
        .push(event, payload, timeoutMs)
        .receive("ok", resolve)
        .receive("error", reject)
        .receive("timeout", () => reject(new Error("Channel push timed out")));
    });
  }
  return { channel, joinState, status: joinState, error, push };
}

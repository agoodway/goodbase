export type Data = Record<string, unknown>; // JSON objects only
export type Descriptor = {
  name: string;
  description: string;
  inputSchema: Data;
};
export type Result =
  | { ok: true; data: Data }
  | { ok: false; error: "invalid" | "unavailable" | "cancelled" | "failed" };
export type Tool = Descriptor & {
  execute(input: Data, signal: AbortSignal): Promise<Result>;
};
export type Host = { register(tool: Tool, signal: AbortSignal): Promise<void> };
export type Owner = {
  child(): Owner;
  add(tool: Tool): Promise<() => void>;
  dispose(): void;
};
export declare function createRegistry(host: Host | null): Owner;
export declare function browserHost(): Host | null;

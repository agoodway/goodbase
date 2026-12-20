import {
  type Host,
  type Owner,
  type Tool,
  browserHost,
  createRegistry,
} from "@agoodway/goodbase-webmcp";
import {
  type ReactNode,
  createContext,
  useContext,
  useLayoutEffect,
  useMemo,
  useRef,
} from "react";

const documents = new WeakMap<
  Document,
  { registry: Owner; users: number; host?: Host }
>();

function mountDocument(host?: Host) {
  const doc = document;
  const entry = documents.get(doc) ?? {
    host,
    registry: createRegistry(host ?? browserHost()),
    users: 0,
  };
  if (entry.host !== host) return;
  documents.set(doc, entry);
  entry.users++;
  const owner = entry.registry.child();
  return {
    owner,
    dispose() {
      owner.dispose();
      if (--entry.users === 0) documents.delete(doc);
    },
  };
}

type Scope = {
  host: Host | null | undefined;
  owner(): Owner | undefined;
  dispose(): void;
};
const Context = createContext<Scope | null>(null);

// Child layout effects run first. Acquire the owner on demand at commit,
// and allow Strict Mode to acquire a fresh one after its cleanup pass.
function scopeFor(parent: Scope | null, host: Host | null | undefined): Scope {
  const effectiveHost = host === undefined ? parent?.host : host;
  let mounted: ReturnType<typeof mountDocument>;
  return {
    host: effectiveHost,
    owner() {
      if (effectiveHost === null) return;
      if (!mounted) {
        if (parent) {
          if (effectiveHost !== parent.host) return;
          const owner = parent.owner()?.child();
          if (!owner) return;
          mounted = { owner, dispose: owner.dispose };
        } else mounted = mountDocument(effectiveHost);
      }
      return mounted?.owner;
    },
    dispose() {
      mounted?.dispose();
      mounted = undefined;
    },
  };
}

/** Mount inside the authenticated route. Include identity, account and permissions in scopeKey. */
export function WebMCPProvider({
  scopeKey,
  children,
  host,
}: { scopeKey: string; children: ReactNode; host?: Host | null }) {
  const parent = useContext(Context);
  // biome-ignore lint/correctness/useExhaustiveDependencies: scopeKey defines the lifetime of this owner.
  const scope = useMemo(() => scopeFor(parent, host), [parent, host, scopeKey]);
  useLayoutEffect(() => scope.dispose, [scope]);
  return <Context.Provider value={scope}>{children}</Context.Provider>;
}

export function useWebMCPTool({
  name,
  description,
  inputSchema,
  execute,
}: Tool): void {
  const scope = useContext(Context);
  const handler = useRef(execute);
  useLayoutEffect(() => {
    handler.current = execute;
  }, [execute]);
  const schema = JSON.stringify(inputSchema);
  useLayoutEffect(() => {
    const owner = scope?.owner()?.child();
    if (!owner) return;
    void owner.add({
      name,
      description,
      inputSchema: JSON.parse(schema),
      execute: (input, signal) => handler.current(input, signal),
    });
    return owner.dispose;
  }, [scope, name, description, schema]);
}

/** Confirm short JSON inputs before one authenticated SDK submission.
 * The endpoint must authorize, deduplicate the key and audit the change.
 */
export function useWebMCPWrite({
  account,
  submit,
  ...descriptor
}: Omit<Tool, "execute"> & {
  account: string;
  submit(
    input: Parameters<Tool["execute"]>[0],
    signal: AbortSignal,
    idempotencyKey: string,
  ): ReturnType<Tool["execute"]>;
}): void {
  useWebMCPTool({
    ...descriptor,
    async execute(input, signal) {
      const values = JSON.stringify(input);
      const preview = [
        descriptor.description,
        descriptor.name,
        account,
        values,
      ].join("\n");
      if (
        !account.trim() ||
        preview.length > 512 ||
        /[\u202a-\u202e\u2066-\u2069]/u.test(preview)
      ) {
        return { ok: false, error: "invalid" };
      }
      if (signal.aborted || !window.confirm(preview) || signal.aborted) {
        return { ok: false, error: "cancelled" };
      }
      return submit(JSON.parse(values), signal, crypto.randomUUID());
    },
  });
}

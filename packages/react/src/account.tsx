import {
  type MeResponse,
  accountHeaders,
  goodBaseWebApiV1MeControllerShow,
  goodBaseWebApiV1MeControllerShowQueryKey,
  goodbase,
} from "@agoodway/goodbase-api-client";
import { skipToken, useQuery } from "@tanstack/react-query";
import { type ReactNode, createContext, useContext, useState } from "react";
import { useAuth } from "./auth";

export type AccountSummary = MeResponse["data"]["account"] & { owner: boolean };
export type AccountScope = {
  userId: string;
  accountId: string;
  accountSlug: string;
};

function accountScope(
  me?: MeResponse["data"],
  slug?: string,
): AccountScope | null {
  if (!slug || me?.account.slug !== slug || !me.account.id || !me.user?.id)
    return null;
  return { userId: me.user.id, accountId: me.account.id, accountSlug: slug };
}

export interface AccountContextValue {
  accountSlug: string;
  account: AccountSummary | null;
  scope?: AccountScope | null;
  role: "owner" | "member" | null;
  permissions: Set<string>;
  scopes: Set<string>;
  isLoading: boolean;
  switchAccount: (slug: string) => void;
}
const AccountContext = createContext<AccountContextValue | null>(null);
export function useAccount() {
  const value = useContext(AccountContext);
  if (!value) throw new Error("useAccount must be used inside AccountProvider");
  return value;
}

export function useMe(slug?: string) {
  const { state } = useAuth();
  const context = useContext(AccountContext);
  const accountSlug = slug ?? context?.accountSlug;
  const headers = accountSlug ? accountHeaders(accountSlug) : undefined;
  // After discovery the SDK key only runs on explicit invalidation. Fetch
  // through the scoped key so both caches receive the same profile.
  const bootstrap = useQuery<MeResponse>({
    queryKey: accountSlug
      ? goodBaseWebApiV1MeControllerShowQueryKey({ headers })
      : ["goodbase", "me"],
    enabled: (query) =>
      state.status === "authenticated" &&
      (query.state.isInvalidated ||
        !accountScope(query.state.data?.data, accountSlug)),
    queryFn: async ({ signal, client, queryKey }) => {
      const known = accountScope(
        client.getQueryData<MeResponse>(queryKey)?.data,
        accountSlug,
      );
      if (known)
        return client.fetchQuery({
          ...goodbase.goodBaseWebApiV1MeControllerShow.queryOptions(known, {}),
          staleTime: 0,
        });
      const { data } = await goodBaseWebApiV1MeControllerShow({
        headers,
        signal,
        throwOnError: true,
      });
      return data;
    },
  });
  const scope = accountScope(bootstrap.data?.data, accountSlug);
  const scoped = useQuery<MeResponse>(
    scope
      ? {
          ...goodbase.goodBaseWebApiV1MeControllerShow.queryOptions(scope, {}),
          initialData: bootstrap.data,
          initialDataUpdatedAt: bootstrap.dataUpdatedAt,
          enabled: state.status === "authenticated",
        }
      : { queryKey: ["goodbase", "pending-me"], queryFn: skipToken },
  );
  return scope ? scoped : bootstrap;
}

export interface AccountProviderProps {
  accountSlug: string;
  onSwitchAccount?: (slug: string) => void;
  children: ReactNode;
}
export function AccountProvider({
  accountSlug: slug,
  onSwitchAccount,
  children,
}: AccountProviderProps) {
  const [selection, setSelection] = useState({ initial: slug, active: slug });
  if (selection.initial !== slug) setSelection({ initial: slug, active: slug });
  const accountSlug =
    onSwitchAccount || selection.initial !== slug ? slug : selection.active;
  const query = useMe(accountSlug);
  const { state } = useAuth();
  const me =
    state.status === "authenticated" &&
    query.data?.data.account.slug === accountSlug
      ? query.data.data
      : null;
  const value: AccountContextValue = {
    accountSlug,
    account: me ? { ...me.account, owner: me.owner } : null,
    scope: accountScope(me ?? undefined, accountSlug),
    role: me?.user ? (me.owner ? "owner" : "member") : null,
    permissions: new Set(me?.permissions),
    scopes: new Set(me ? me.credential.scopes : state.scopes),
    isLoading: state.status === "loading" || query.isLoading,
    switchAccount:
      onSwitchAccount ?? ((active) => setSelection({ initial: slug, active })),
  };
  return (
    <AccountContext.Provider value={value}>{children}</AccountContext.Provider>
  );
}

export interface AccessOptions {
  mode?: "all" | "any";
}
function matches(
  values: Set<string>,
  required: string | string[],
  { mode }: AccessOptions = {},
) {
  if (typeof required === "string") return values.has(required);
  return mode === "any"
    ? required.some((key) => values.has(key))
    : required.every((key) => values.has(key));
}
export function usePermission(
  permission: string | string[],
  options?: AccessOptions,
) {
  return matches(useAccount().permissions, permission, options);
}
export function useHasScope(scope: string | string[], options?: AccessOptions) {
  return matches(useAccount().scopes, scope, options);
}
export interface CanProps extends AccessOptions {
  permission?: string | string[];
  scope?: string | string[];
  children: ReactNode;
  fallback?: ReactNode;
}
export function Can({
  permission,
  scope,
  children,
  fallback = null,
  mode,
}: CanProps) {
  const { permissions, scopes } = useAccount();
  return (permission === undefined ||
    matches(permissions, permission, { mode })) &&
    (scope === undefined || matches(scopes, scope, { mode }))
    ? children
    : fallback;
}

import { afterEach, beforeEach, expect, test } from "bun:test";
import { AuthStore, type StorageLike } from "@agoodway/goodbase-api-client";
import {
  AuthProvider,
  createGoodBaseQueryClient,
} from "@agoodway/goodbase-react";
import { QueryClientProvider } from "@tanstack/react-query";
import { Window } from "happy-dom";
import { type ReactNode, act } from "react";
import type { Root } from "react-dom/client";
import { RelatedRecords } from "./related_records";
import { ResourceAutocomplete } from "./resource_autocomplete";
import { ResourceSearch } from "./resource_search";

const CONFIG = {
  goodbaseUrl: "http://localhost:4000",
  oauthClientId: "22222222-2222-4222-8222-222222222222",
  oauthScopes: "api:read",
  redirectUri: "http://localhost:3000/auth/callback",
};
const LIMITS = {
  suggest_default: 8,
  suggest_max: 25,
  search_default: 20,
  search_max: 100,
  resolve_max: 100,
  term_max: 500,
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
const hit = (id: string) => ({
  resource: "cities",
  id,
  title: `City ${id}`,
  metadata: {},
  highlights: {},
});

class MemoryStorage implements StorageLike {
  private readonly map = new Map<string, string>();
  getItem(key: string) {
    return this.map.get(key) ?? null;
  }
  setItem(key: string, value: string) {
    this.map.set(key, value);
  }
  removeItem(key: string) {
    this.map.delete(key);
  }
}

interface Call {
  path: string;
  body: { [key: string]: unknown; ids?: string[] } | null;
  respond: (body: unknown, status?: number) => Promise<void>;
}

let browser: Window;
let root: Root;
let calls: Call[];
let store: AuthStore;

async function flush() {
  for (let i = 0; i < 5; i++)
    await act(async () => {
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
}

const fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
  const request = new Request(input, init);
  const body =
    request.method === "POST"
      ? ((await request.clone().json()) as Call["body"])
      : null;
  return new Promise<Response>((resolve) =>
    calls.push({
      path: new URL(request.url).pathname,
      body,
      respond: async (data, status = 200) => {
        resolve(json(data, status));
        await flush();
      },
    }),
  );
}) as typeof globalThis.fetch;

function take(path: string) {
  const index = calls.findIndex((call) => call.path === path);
  if (index < 0) throw new Error(`no pending ${path}`);
  return calls.splice(index, 1)[0] as Call;
}

beforeEach(async () => {
  browser = new Window({ url: "http://localhost:3000/" });
  Object.assign(globalThis, {
    IS_REACT_ACT_ENVIRONMENT: true,
    window: browser,
    document: browser.document,
    HTMLElement: browser.HTMLElement,
  });
  const { createRoot } = await import("react-dom/client");
  root = createRoot(
    browser.document.body.appendChild(
      browser.document.createElement("div"),
    ) as unknown as HTMLElement,
  );
  calls = [];
  store = new AuthStore({
    config: CONFIG,
    storage: new MemoryStorage(),
    fetch: (async () =>
      json({
        access_token: "at_1",
        refresh_token: "rt_1",
        token_type: "Bearer",
        expires_in: 3600,
      })) as unknown as typeof globalThis.fetch,
  });
  const url = new URL(await store.startLogin());
  await store.handleCallback(
    new URLSearchParams({
      code: "code",
      state: url.searchParams.get("state") ?? "",
      iss: CONFIG.goodbaseUrl,
    }),
  );
});

afterEach(async () => {
  await act(async () => root.unmount());
  await browser.close();
});

async function mount(node: () => ReactNode) {
  const queryClient = createGoodBaseQueryClient();
  const render = () =>
    act(async () =>
      root.render(
        <AuthProvider
          store={store}
          config={CONFIG}
          queryClient={queryClient}
          clientConfig={{ fetch }}
        >
          <QueryClientProvider client={queryClient}>
            {node()}
          </QueryClientProvider>
        </AuthProvider>,
      ),
    );
  await render();
  await flush();
  return render;
}

async function type(field: HTMLInputElement, value: string) {
  let proto = Object.getPrototypeOf(field);
  while (proto && !Object.getOwnPropertyDescriptor(proto, "value"))
    proto = Object.getPrototypeOf(proto);
  await act(async () => {
    Object.getOwnPropertyDescriptor(proto, "value")?.set?.call(field, value);
    field.dispatchEvent(new window.Event("input", { bubbles: true }));
  });
}

const input = () =>
  document.querySelector('[role="combobox"]') as unknown as HTMLInputElement;

test("draft changes hide previous matches and never submit automatically", async () => {
  let query = "a";
  const render = await mount(() => (
    <RelatedRecords
      accountSlug="acme"
      resource="cities"
      query={query}
      minChars={3}
      debounce={1}
    />
  ));
  const button = () => document.querySelector("button");
  expect(button()?.disabled).toBe(true);
  query = "Paris";
  await render();
  await flush();
  expect(calls).toHaveLength(0);
  await act(async () => button()?.click());
  await flush();
  const request = take("/api/v1/search/similar");
  expect(request.body?.q).toBe("Paris");
  await request.respond({
    data: [{ id: "1", title: "Paris, France", path: "/paris" }],
  });
  expect(document.querySelector("a")?.getAttribute("href")).toBe("/paris");
  query = "Barcelona";
  await render();
  await flush();
  expect(document.querySelector("a")).toBeNull();
  expect(calls).toHaveLength(0);
});

test("duplicate checks accept 8000 trimmed scalars but not one more", async () => {
  const limit = `${"😀".repeat(7998)}e\u0301`;
  let query = `${limit}x`;
  const render = await mount(() => (
    <RelatedRecords
      accountSlug="acme"
      resource="cities"
      query={query}
      debounce={0}
    />
  ));
  const button = () => document.querySelector("button");
  expect(button()?.disabled).toBe(true);
  expect(document.body.textContent).toContain("8,000 characters or fewer");
  await act(async () => button()?.click());
  await flush();
  expect(calls).toEqual([]);
  query = `  ${limit}\n`;
  await render();
  await flush();
  expect(button()?.disabled).toBe(false);
  expect(document.body.textContent).not.toContain("8,000");
  await act(async () => button()?.click());
  await flush();
  await take("/api/v1/search/similar").respond({
    data: [{ id: "city7", title: "  ", path: "/cities/7" }],
  });
  expect(document.querySelector("a")?.textContent).toBe("city7");
});

test("101 chips stay until a complete retry, then lose only absent IDs in one change", async () => {
  const ids = Array.from({ length: 101 }, (_, i) => String(101 - i));
  const changes: string[][] = [];
  await mount(() => (
    <ResourceAutocomplete
      accountSlug="acme"
      resource="cities"
      label="Cities"
      multiple
      value={ids}
      onChange={(value) => changes.push(value)}
    />
  ));
  await take("/api/v1/search/resources").respond({ data: [], limits: LIMITS });
  const first = take("/api/v1/search/resolve");
  const second = take("/api/v1/search/resolve");
  const [big, small] =
    first.body?.ids?.length === 100 ? [first, second] : [second, first];
  await small.respond(
    { errors: { detail: "Search is temporarily unavailable" } },
    503,
  );
  await big.respond({ data: ids.slice(1, 100).reverse().map(hit) });
  expect(changes).toEqual([]);
  expect(document.querySelectorAll(".gb-chips li").length).toBe(101);
  const alert = document.querySelector('[role="alert"]');
  expect(alert?.textContent).toContain("Couldn't confirm the selection.");

  await act(async () =>
    (alert?.querySelector("button") as unknown as HTMLElement).click(),
  );
  await take("/api/v1/search/resolve").respond({ data: [] });
  expect(changes).toEqual([ids.slice(1, 100)]);
});

test("a form reset can reintroduce the same missing ID", async () => {
  let value: string | null = "7";
  const changes: (string | null)[] = [];
  const render = await mount(() => (
    <ResourceAutocomplete
      accountSlug="acme"
      resource="cities"
      label="City"
      value={value}
      onChange={(id) => changes.push(id)}
    />
  ));
  await take("/api/v1/search/resources").respond({ data: [], limits: LIMITS });
  await take("/api/v1/search/resolve").respond({ data: [] });
  await render();
  expect(changes).toEqual([null]);
  value = null;
  await render();
  value = "7";
  await render();
  expect(changes).toEqual([null, null]);
});

test("editing a term hides the old suggestions during debounce", async () => {
  let debounce = 0;
  const changes: (string | null)[] = [];
  const render = await mount(() => (
    <ResourceAutocomplete
      accountSlug="acme"
      resource="cities"
      label="City"
      value={null}
      filters={{ code: " OR " }}
      minChars={1}
      debounce={debounce}
      onChange={(id) => changes.push(id)}
    />
  ));
  const field = input();
  await act(async () => field.focus());
  await type(field, " p ");
  await flush();
  const request = take("/api/v1/search/suggest");
  expect(request.body).toEqual({
    q: "p",
    resource: "cities",
    profile: "typeahead",
    min_chars: 1,
    filters: { code: " OR " },
  });
  await request.respond({ data: [hit("1")] });
  expect(document.querySelector('[role="option"]')?.textContent).toBe("City 1");
  debounce = 500;
  await render();
  await type(field, "Boston");
  expect(document.querySelector('[role="option"]')).toBeNull();
  await act(async () => {
    field.dispatchEvent(
      new browser.KeyboardEvent("keydown", {
        key: "Enter",
        bubbles: true,
      }) as unknown as Event,
    );
  });
  expect(changes).toEqual([]);
});

test("returning to the first filters keeps a city confirmed by the latest request", async () => {
  let country = "us";
  const changes: (string | null)[] = [];
  const render = await mount(() => (
    <ResourceAutocomplete
      accountSlug="acme"
      resource="cities"
      label="City"
      filters={{ country_id: country }}
      value="7"
      onChange={(value) => changes.push(value)}
    />
  ));
  await take("/api/v1/search/resources").respond({ data: [], limits: LIMITS });
  const us = take("/api/v1/search/resolve");
  country = "ca";
  await render();
  await flush();
  const ca = take("/api/v1/search/resolve");
  country = "us";
  await render();
  await flush();
  const again = take("/api/v1/search/resolve");
  await again.respond({ data: [hit("7")] });
  await ca.respond({ data: [] });
  await us.respond({ data: [] });
  expect(changes).toEqual([]);
  expect(input().value).toBe("City 7");
});

test("keyboard selection uses server suggestions with the picker's filters", async () => {
  const changes: (string | null)[] = [];
  await mount(() => (
    <ResourceAutocomplete
      accountSlug="acme"
      resource="cities"
      label="City"
      filters={{ country_id: "ca" }}
      debounce={0}
      value={null}
      onChange={(value) => changes.push(value)}
    />
  ));
  const field = input();
  await act(async () => field.focus());
  await type(field, "a");
  await flush();
  expect(
    calls.filter((call) => call.path === "/api/v1/search/suggest"),
  ).toEqual([]);
  expect(document.querySelector("output")?.textContent).toBe(
    "Type 2 or more characters",
  );

  await type(field, "to");
  await flush();
  const suggest = take("/api/v1/search/suggest");
  expect(suggest.body).toEqual({
    resource: "cities",
    q: "to",
    profile: "typeahead",
    filters: { country_id: "ca" },
  });
  await suggest.respond({ data: [hit("4"), hit("5")] });
  const key = (name: string) =>
    act(async () => {
      field.dispatchEvent(
        new browser.KeyboardEvent("keydown", {
          key: name,
          bubbles: true,
        }) as unknown as Event,
      );
    });
  await key("ArrowDown");
  await key("Enter");
  expect(changes).toEqual(["5"]);
});

test("ResourceSearch keeps groups with no initial allocation reachable and retries at their cursor", async () => {
  await mount(() => (
    <ResourceSearch
      accountSlug="acme"
      resources={["cities", "states"]}
      q="or"
      limit={1}
    />
  ));
  const states = { resource: "states", label: "States" };
  await take("/api/v1/search").respond({
    data: [hit("1")],
    groups: [
      { resource: "cities", label: "Cities", status: "ok", next_after: null },
      { ...states, status: "ok", next_after: "s0" },
    ],
    partial: false,
    warnings: [],
  });
  const group = () => document.querySelector('section[aria-label="States"]');
  expect(group()?.textContent).toContain("Load more");
  expect(document.body.textContent).not.toContain("No results");
  await act(async () => group()?.querySelector("button")?.click());
  const more = take("/api/v1/search");
  expect(more.body).toMatchObject({ group: "states", after: "s0" });
  await more.respond({
    data: [],
    groups: [
      { ...states, status: "failed", reason: "timeout", retry_after: "s1" },
    ],
    partial: true,
    warnings: [{ resource: "states", reason: "timeout" }],
  });
  expect(group()?.textContent).toContain("Retry");
  await act(async () => group()?.querySelector("button")?.click());
  const retry = take("/api/v1/search");
  expect(retry.body).toMatchObject({ group: "states", after: "s1" });
  await retry.respond({
    data: [{ ...hit("2"), resource: "states", title: "Oregon" }],
    groups: [{ ...states, status: "ok", next_after: null }],
    partial: false,
    warnings: [],
  });
  expect(group()?.textContent).toContain("Oregon");
  expect(document.body.textContent).toContain("City 1");
  expect(document.body.textContent).not.toContain("Retry");
});

test("ResourceSearch waits for a long enough term and only reports empty after a response", async () => {
  let q = "  ";
  const render = await mount(() => (
    <ResourceSearch accountSlug="acme" resource="cities" q={q} minChars={3} />
  ));
  expect(document.querySelector("section, .gb-spinner")).toBeNull();
  q = "ab";
  await render();
  expect(document.body.textContent).toContain("Type 3 or more characters");
  expect(document.querySelector("section, .gb-spinner")).toBeNull();
  expect(calls).toEqual([]);
  q = "abc";
  await render();
  await flush();
  await take("/api/v1/search").respond({ data: [], next_after: null });
  expect(document.body.textContent).toContain("No results");
});

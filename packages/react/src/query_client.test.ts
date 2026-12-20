import { describe, expect, test } from "bun:test";
import { ApiError } from "@agoodway/goodbase-api-client";
import { createGoodBaseQueryClient } from "./query_client";

describe("createGoodBaseQueryClient", () => {
  test("skips retries for 401, 403, and 404 errors and retries transient errors once", () => {
    const client = createGoodBaseQueryClient();
    const retry = client.getDefaultOptions().queries?.retry;
    expect(typeof retry).toBe("function");
    if (typeof retry !== "function") return;

    const apiErr = (status: number) =>
      new ApiError({ status, detail: `HTTP ${status}`, fieldErrors: {} });

    expect(retry(0, apiErr(401))).toBe(false);
    expect(retry(0, apiErr(403))).toBe(false);
    expect(retry(0, apiErr(404))).toBe(false);
    expect(retry(0, apiErr(500))).toBe(true);
    expect(retry(1, apiErr(500))).toBe(false);
  });
});

test("caller defaults preserve GoodBase retry and other options", () => {
  const defaults = createGoodBaseQueryClient({
    defaultOptions: { queries: { staleTime: 42 }, mutations: { retry: 1 } },
  }).getDefaultOptions();
  expect(defaults.queries?.staleTime).toBe(42);
  expect(typeof defaults.queries?.retry).toBe("function");
  expect(defaults.mutations?.retry).toBe(1);
});

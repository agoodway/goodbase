import { expect, test } from "bun:test";
import {
  getAccountProfileInfiniteOptions,
  getAccountUsageInfiniteOptions,
} from "./generated/@tanstack/react-query.gen";

for (const options of [
  getAccountProfileInfiniteOptions,
  getAccountUsageInfiniteOptions,
]) {
  test(`${options.name} stops at the last page`, () => {
    const { initialPageParam, getNextPageParam } = options({
      query: { page: 2, page_size: 10 },
    });
    expect(initialPageParam).toBe(2);
    const result = { items: [], total: 21 };
    expect(getNextPageParam(result, [result], 2, [2])).toBe(3);
    expect(getNextPageParam(result, [result], 3, [2, 3])).toBeUndefined();
  });
}

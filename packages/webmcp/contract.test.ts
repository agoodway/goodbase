import { expect, test } from "bun:test";
import v from "../../app/apps/goodbase/test/fixtures/webmcp/v1.json";

test("discovery and invocation share the v1 contract", () => {
  expect(v.list.reply.tools[0]?.name).toBe(v.call.input.name);
  expect(v.invalid.args.q).toBe(5);
});

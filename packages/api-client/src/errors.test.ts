import { describe, expect, test } from "bun:test";
import { ApiError, parseApiError } from "./errors";

describe("parseApiError", () => {
  test("parses Goodbase detail error envelope", () => {
    const err = parseApiError({ errors: { detail: "Not found" } }, 404);
    expect(err).toBeInstanceOf(ApiError);
    expect(err.status).toBe(404);
    expect(err.detail).toBe("Not found");
    expect(err.fieldErrors).toEqual({});
  });

  test("parses Goodbase 422 field error map", () => {
    const err = parseApiError(
      {
        errors: {
          time_zone: ["is not a valid IANA time zone"],
          filename: ["can't be blank"],
        },
      },
      422,
    );
    expect(err.status).toBe(422);
    expect(err.fieldErrors).toEqual({
      time_zone: ["is not a valid IANA time zone"],
      filename: ["can't be blank"],
    });
    expect(err.detail).toContain("time_zone");
  });

  test("parses OAuth 2.1 error payload", () => {
    const err = parseApiError(
      { error: "invalid_grant", error_description: "Refresh token revoked" },
      400,
    );
    expect(err.status).toBe(400);
    expect(err.oauthError).toBe("invalid_grant");
    expect(err.detail).toBe("Refresh token revoked");
  });

  test("preserves an existing ApiError instance", () => {
    const original = new ApiError({
      status: 403,
      detail: "Forbidden",
      fieldErrors: {},
    });
    expect(parseApiError(original)).toBe(original);
  });
});

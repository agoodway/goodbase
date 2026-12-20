import { describe, expect, test } from "bun:test";
import {
  formatByteSize,
  formatDate,
  formatDateTime,
  formatTime,
  formatTimestampUtc,
} from "./format";

describe("GoodBase formatting utilities", () => {
  test("formatTimestampUtc formats ISO timestamps as YYYY-MM-DD HH:MM UTC", () => {
    expect(formatTimestampUtc("2026-04-09T14:05:30Z")).toBe(
      "2026-04-09 14:05 UTC",
    );
    expect(formatTimestampUtc(null)).toBe("—");
  });

  test("formatByteSize formats byte counts cleanly", () => {
    expect(formatByteSize(512)).toBe("512 B");
    expect(formatByteSize(2048)).toBe("2.0 KB");
    expect(formatByteSize(5 * 1024 * 1024)).toBe("5.0 MB");
  });
});

test("time zones adjust both calendar and clock", () => {
  const iso = "2026-04-09T02:05:30Z";
  expect(formatDateTime(iso)).toBe(formatTimestampUtc(iso));
  const options = { timeZone: "America/New_York" };
  expect(formatDate(iso, options)).toBe("2026-04-08");
  expect(formatTime(iso, options)).toContain("22:05");
});

/**
 * Formats an ISO-8601 timestamp as `YYYY-MM-DD HH:MM UTC` per DESIGN.md.
 */
export function formatTimestampUtc(iso: string | null | undefined): string {
  if (!iso) return "—";
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return iso;
  const pad = (n: number) => String(n).padStart(2, "0");
  return `${date.getUTCFullYear()}-${pad(date.getUTCMonth() + 1)}-${pad(date.getUTCDate())} ${pad(date.getUTCHours())}:${pad(date.getUTCMinutes())} UTC`;
}

export function formatByteSize(bytes: number): string {
  if (bytes < 1024) return `${bytes} B`;
  const units = ["KB", "MB", "GB", "TB"];
  let value = bytes / 1024;
  let unitIdx = 0;
  while (value >= 1024 && unitIdx < units.length - 1) {
    value /= 1024;
    unitIdx += 1;
  }
  return `${value.toFixed(value >= 10 ? 0 : 1)} ${units[unitIdx] ?? "B"}`;
}

export interface DateFormatOptions {
  timeZone?: string;
  locale?: string;
}

type Timestamp = string | number | Date | null | undefined;

function display(
  value: Timestamp,
  options: DateFormatOptions,
  part: "date" | "time" | "both",
) {
  if (value == null || value === "") return "—";
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return String(value);
  const { locale, timeZone = "UTC" } = options;
  if (locale) {
    return new Intl.DateTimeFormat(locale, {
      timeZone,
      dateStyle: part === "time" ? undefined : "medium",
      timeStyle: part === "date" ? undefined : "short",
    }).format(date);
  }
  const format = new Intl.DateTimeFormat("en-US", {
    timeZone,
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
    hour: "2-digit",
    minute: "2-digit",
    hourCycle: "h23",
  });
  const parts = Object.fromEntries(
    format.formatToParts(date).map((p) => [p.type, p.value]),
  );
  const day = `${parts.year}-${parts.month}-${parts.day}`;
  const clock = `${parts.hour}:${parts.minute} ${timeZone}`;
  return part === "date" ? day : part === "time" ? clock : `${day} ${clock}`;
}

export const formatDate = (value: Timestamp, options: DateFormatOptions = {}) =>
  display(value, options, "date");
export const formatTime = (value: Timestamp, options: DateFormatOptions = {}) =>
  display(value, options, "time");
export const formatDateTime = (
  value: Timestamp,
  options: DateFormatOptions = {},
) => display(value, options, "both");

/** Elapsed units compare instants, so the result is independent of time zone. */
export function formatRelativeTime(
  value: Timestamp,
  { locale = "en-US" }: DateFormatOptions = {},
) {
  if (value == null || value === "") return "—";
  const seconds = (new Date(value).getTime() - Date.now()) / 1000;
  if (!Number.isFinite(seconds)) return String(value);
  const formatter = new Intl.RelativeTimeFormat(locale, { numeric: "auto" });
  for (const [unit, size] of [
    ["year", 31536000],
    ["month", 2592000],
    ["day", 86400],
    ["hour", 3600],
    ["minute", 60],
  ] as const) {
    if (Math.abs(seconds) >= size)
      return formatter.format(Math.round(seconds / size), unit);
  }
  return formatter.format(Math.round(seconds), "second");
}

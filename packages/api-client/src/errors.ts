export interface ApiErrorShape {
  status: number;
  detail: string;
  fieldErrors: Record<string, string[]>;
  oauthError?: string;
  refreshRetryable?: boolean;
}

export class ApiError extends Error implements ApiErrorShape {
  readonly status: number;
  readonly detail: string;
  readonly fieldErrors: Record<string, string[]>;
  readonly oauthError?: string;
  readonly refreshRetryable?: boolean;

  constructor(shape: ApiErrorShape) {
    super(shape.detail);
    this.name = "ApiError";
    this.status = shape.status;
    this.detail = shape.detail;
    this.fieldErrors = shape.fieldErrors;
    this.oauthError = shape.oauthError;
    this.refreshRetryable = shape.refreshRetryable;
  }
}

export function isRefreshRejected(error: unknown): boolean {
  if (!(error instanceof ApiError)) return false;
  if (error.oauthError === "invalid_grant") return true;
  return (
    error.status >= 400 &&
    error.status < 500 &&
    error.status !== 408 &&
    error.status !== 429 &&
    error.oauthError !== "server_error" &&
    error.oauthError !== "temporarily_unavailable"
  );
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

/**
 * Normalizes Goodbase JSON API error envelopes:
 * - `{"errors": {"detail": "..."}}`
 * - `{"errors": {"field": ["..."]}}` (422 validation errors)
 * - OAuth error responses `{"error": "...", "error_description": "..."}`
 * - Native `Error` or unknown thrown values.
 */
export function parseApiError(error: unknown, fallbackStatus = 0): ApiError {
  if (error instanceof ApiError) {
    return error;
  }

  if (isRecord(error)) {
    const status =
      typeof error.status === "number" ? error.status : fallbackStatus;

    if (typeof error.error === "string") {
      const description =
        typeof error.error_description === "string" &&
        error.error_description.length > 0
          ? error.error_description
          : error.error;
      return new ApiError({
        status,
        detail: description,
        fieldErrors: {},
        oauthError: error.error,
      });
    }

    if (isRecord(error.errors)) {
      const errors = error.errors;
      const detail =
        typeof errors.detail === "string" && errors.detail.length > 0
          ? errors.detail
          : null;

      const fieldErrors: Record<string, string[]> = {};
      for (const [key, value] of Object.entries(errors)) {
        if (key === "detail") continue;
        if (Array.isArray(value)) {
          const messages = value.filter(
            (item): item is string => typeof item === "string",
          );
          if (messages.length > 0) {
            fieldErrors[key] = messages;
          }
        } else if (typeof value === "string") {
          fieldErrors[key] = [value];
        }
      }

      const firstFieldEntry = Object.entries(fieldErrors)[0];
      const derivedDetail =
        detail ??
        (firstFieldEntry
          ? `${firstFieldEntry[0]}: ${firstFieldEntry[1].join(", ")}`
          : status > 0
            ? `Request failed with status ${status}`
            : "Request failed");

      return new ApiError({
        status,
        detail: derivedDetail,
        fieldErrors,
      });
    }

    if (typeof error.message === "string" && error.message.length > 0) {
      return new ApiError({
        status,
        detail: error.message,
        fieldErrors: {},
      });
    }
  }

  if (error instanceof Error) {
    return new ApiError({
      status: fallbackStatus,
      detail: error.message || "Unexpected error",
      fieldErrors: {},
    });
  }

  return new ApiError({
    status: fallbackStatus,
    detail:
      typeof error === "string" && error.length > 0
        ? error
        : fallbackStatus > 0
          ? `Request failed with status ${fallbackStatus}`
          : "Unexpected error",
    fieldErrors: {},
  });
}

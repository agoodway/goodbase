use std::fmt;

use serde_json::Value;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ApiError {
    Transport(String),
    Unauthorized,
    Forbidden(String),
    NotFound(String),
    Validation(String),
    Http { status: u16, detail: String },
    Decode(String),
    InvalidConfig(String),
}

impl ApiError {
    /// Converts a non-2xx HTTP status code and response body into a structured [`ApiError`],
    /// recognizing Goodbase JSON error envelopes (`{"errors": {"detail": ...}}`,
    /// `{"errors": {"field": [...]}}`, `{"errors": {"entries": [...]}}`) and OAuth
    /// error responses (`{"error": ..., "error_description": ...}`).
    pub fn from_http_response(status: u16, body: &[u8]) -> Self {
        if status == 401 {
            return Self::Unauthorized;
        }

        let detail = extract_error_detail(status, body);
        match status {
            403 => Self::Forbidden(detail),
            404 => Self::NotFound(detail),
            422 => Self::Validation(detail),
            _ => Self::Http { status, detail },
        }
    }
}

/// Extracts the documented Goodbase `{"errors": ...}` explanation from an HTTP
/// error body, if present:
/// - `{"errors": {"detail": "..."}}`
/// - `{"errors": {"<field>": ["...", ...]}}`
pub fn documented_errors_detail(body: &[u8]) -> Option<String> {
    let Value::Object(map) = serde_json::from_slice::<Value>(body).ok()? else {
        return None;
    };
    map.get("errors")
        .and_then(Value::as_object)
        .and_then(extract_errors_object)
}

fn extract_error_detail(status: u16, body: &[u8]) -> String {
    if let Ok(Value::Object(map)) = serde_json::from_slice::<Value>(body) {
        if let Some(detail) = extract_oauth_error(&map) {
            return detail;
        }
        if let Some(detail) = map
            .get("errors")
            .and_then(Value::as_object)
            .and_then(extract_errors_object)
        {
            return detail;
        }
        if let Some(message) = map
            .get("message")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
        {
            return message.to_string();
        }
    }

    if let Ok(text) = std::str::from_utf8(body) {
        let trimmed = text.trim();
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
    }

    format!("Request failed with status {status}")
}

fn extract_oauth_error(map: &serde_json::Map<String, Value>) -> Option<String> {
    let error = map.get("error").and_then(Value::as_str)?;
    if let Some(description) = map
        .get("error_description")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
    {
        return Some(description.to_string());
    }
    Some(error.to_string())
}

fn extract_errors_object(errors: &serde_json::Map<String, Value>) -> Option<String> {
    if let Some(detail) = errors
        .get("detail")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
    {
        return Some(detail.to_string());
    }

    let mut parts = Vec::new();
    for (field, value) in errors {
        if field == "detail" {
            continue;
        }
        match value {
            Value::Array(items) => {
                let messages = format_error_array(items);
                if !messages.is_empty() {
                    parts.push(format!("{field}: {messages}"));
                }
            }
            Value::String(msg) if !msg.is_empty() => {
                parts.push(format!("{field}: {msg}"));
            }
            _ => {}
        }
    }

    if parts.is_empty() {
        None
    } else {
        Some(parts.join("; "))
    }
}

fn format_error_array(items: &[Value]) -> String {
    let mut messages = Vec::new();
    for item in items {
        match item {
            Value::String(s) if !s.is_empty() => messages.push(s.clone()),
            Value::Object(obj) => {
                let field = obj.get("field").and_then(Value::as_str);
                let message = obj.get("message").and_then(Value::as_str);
                let index = obj.get("index").and_then(Value::as_u64);
                match (index, field, message) {
                    (Some(idx), Some(f), Some(m)) => messages.push(format!("[{idx}].{f}: {m}")),
                    (None, Some(f), Some(m)) => messages.push(format!("{f}: {m}")),
                    (_, _, Some(m)) => messages.push(m.to_string()),
                    _ => {}
                }
            }
            _ => {}
        }
    }
    messages.join(", ")
}

impl fmt::Display for ApiError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Transport(msg) => write!(f, "transport error: {msg}"),
            Self::Unauthorized => write!(f, "unauthorized"),
            Self::Forbidden(msg) => write!(f, "forbidden: {msg}"),
            Self::NotFound(msg) => write!(f, "not found: {msg}"),
            Self::Validation(msg) => write!(f, "validation error: {msg}"),
            Self::Http { status, detail } => write!(f, "HTTP {status}: {detail}"),
            Self::Decode(msg) => write!(f, "decode error: {msg}"),
            Self::InvalidConfig(msg) => write!(f, "invalid config: {msg}"),
        }
    }
}

impl std::error::Error for ApiError {}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    #[test]
    fn parses_goodbase_error_envelopes_by_status() {
        assert_eq!(
            ApiError::from_http_response(401, br#"{"errors":{"detail":"Invalid token"}}"#),
            ApiError::Unauthorized
        );

        assert_eq!(
            ApiError::from_http_response(403, br#"{"errors":{"detail":"Insufficient scope"}}"#),
            ApiError::Forbidden("Insufficient scope".to_string())
        );

        assert_eq!(
            ApiError::from_http_response(404, br#"{"errors":{"detail":"Not found"}}"#),
            ApiError::NotFound("Not found".to_string())
        );

        let validation_body =
            serde_json::to_vec(&json!({ "errors": { "time_zone": ["is not a valid time zone"] } }))
                .unwrap();
        assert_eq!(
            ApiError::from_http_response(422, &validation_body),
            ApiError::Validation("time_zone: is not a valid time zone".to_string())
        );

        let entries_body = serde_json::to_vec(&json!({
            "errors": {
                "entries": [{ "index": 0, "field": "delivery", "message": "is invalid" }]
            }
        }))
        .unwrap();
        assert_eq!(
            ApiError::from_http_response(422, &entries_body),
            ApiError::Validation("entries: [0].delivery: is invalid".to_string())
        );

        let oauth_body = serde_json::to_vec(&json!({
            "error": "invalid_grant",
            "error_description": "Refresh token expired"
        }))
        .unwrap();
        assert_eq!(
            ApiError::from_http_response(400, &oauth_body),
            ApiError::Http {
                status: 400,
                detail: "Refresh token expired".to_string(),
            }
        );

        assert_eq!(
            ApiError::from_http_response(503, b"Service unavailable"),
            ApiError::Http {
                status: 503,
                detail: "Service unavailable".to_string(),
            }
        );

        assert_eq!(
            ApiError::from_http_response(500, b""),
            ApiError::Http {
                status: 500,
                detail: "Request failed with status 500".to_string(),
            }
        );
    }
}

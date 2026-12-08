//! Sends a request to the configured server.

use crate::{NAME, args::Args, commands::Method, config, output::Error, request::Request};
use std::time::Duration;

const TIMEOUT: Duration = Duration::from_secs(30);

/// Sends `request` and returns the body of a successful (2xx) response.
pub fn execute(request: &Request, args: &Args<'_>) -> Result<Vec<u8>, Error> {
    let connection = config::resolve(args.flag("--env"))?;
    // A key is only ever sent to an endpoint that needs one.
    let key = if request.requires_api_key {
        Some(connection.api_key.as_deref().ok_or_else(|| {
            format!(
                "no API key configured. Run '{NAME} configure --api-key <key>' or set {}_API_KEY.",
                config::prefix()
            )
        })?)
    } else {
        None
    };
    let url = &connection.base_url;
    let agent: ureq::Agent = ureq::Agent::config_builder()
        .http_status_as_error(false)
        // A redirect is reported, never followed: following one would drop
        // the key and turn a write into a read.
        .max_redirects(0)
        .max_redirects_will_error(false)
        .timeout_global(Some(TIMEOUT))
        .user_agent(concat!(
            env!("CARGO_PKG_NAME"),
            "/",
            env!("CARGO_PKG_VERSION")
        ))
        .build()
        .into();
    // Checked here so each problem gets its own message, and so that
    // neither message can carry the key.
    let address = format!("{url}{}", request.path);
    let uri: ureq::http::Uri = address.parse().map_err(|_| {
        format!(
            "the request URL is not valid: {address}. \
             Percent-encode spaces and special characters in the path and query."
        )
    })?;
    let mut builder = ureq::http::Request::builder()
        .method(request.method.as_str())
        .uri(uri)
        .header("Accept", "application/json")
        .header("Content-Type", "application/json");
    if let Some(key) = key {
        let value = ureq::http::HeaderValue::from_str(&format!("Bearer {key}")).map_err(
            |_| "the API key has characters that cannot be sent. Check it for line breaks.",
        )?;
        builder = builder.header("Authorization", value);
    }
    // Bodyless writes still send `Content-Length: 0`; some proxies reject
    // them with 411 Length Required otherwise.
    let body: Option<&[u8]> = match (&request.body, request.method) {
        (Some(body), _) => Some(body),
        (None, Method::Post | Method::Put | Method::Patch) => Some(b""),
        (None, _) => None,
    };
    let invalid = |_| Error::from("the request could not be built.");
    let result = match body {
        Some(body) => agent.run(builder.body(body).map_err(invalid)?),
        None => agent.run(builder.body(()).map_err(invalid)?),
    };
    let mut response = result.map_err(|e| format!("request to {url} failed: {e}"))?;
    let status = response.status().as_u16();
    let body = response
        .body_mut()
        .with_config()
        .limit(u64::MAX)
        .read_to_vec()
        .map_err(|e| format!("could not read the API response: {e}"))?;
    if (300..400).contains(&status) {
        let location = response
            .headers()
            .get("location")
            .and_then(|value| value.to_str().ok());
        return Err(match location {
            Some(location) => {
                format!("{status} redirected to {location}. Check the base URL.")
            }
            None => format!("{status} redirected. Check the base URL."),
        }
        .into());
    }
    if (200..300).contains(&status) {
        Ok(body)
    } else {
        Err(failure(status, &body).into())
    }
}

/// What an error response says: its status, then the API's own explanation
/// when the body has one in a shape the API documents.
fn failure(status: u16, body: &[u8]) -> String {
    let errors = serde_json::from_slice::<serde_json::Value>(body)
        .ok()
        .and_then(|value| value.get("errors").cloned());
    let detail = match &errors {
        // `{"errors": {"detail": "..."}}`
        Some(errors) if errors["detail"].is_string() => errors["detail"].as_str().map(String::from),
        // A validation failure: `{"errors": {"<field>": ["...", ...]}}`
        Some(serde_json::Value::Object(fields)) => {
            let fields: Vec<String> = fields
                .iter()
                .filter_map(|(field, messages)| {
                    let messages: Vec<&str> = messages
                        .as_array()?
                        .iter()
                        .filter_map(serde_json::Value::as_str)
                        .collect();
                    (!messages.is_empty()).then(|| format!("{field}: {}", messages.join(", ")))
                })
                .collect();
            (!fields.is_empty()).then(|| fields.join("; "))
        }
        _ => None,
    };
    match detail {
        Some(detail) => format!("{status} {detail}"),
        None => status.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::failure;

    #[test]
    fn failures_show_the_status_and_any_documented_explanation() {
        assert_eq!(
            failure(404, br#"{"errors":{"detail":"Not Found"}}"#),
            "404 Not Found"
        );
        assert_eq!(
            failure(
                422,
                br#"{"errors":{"name":["can't be blank"],"size":["a","b"]}}"#
            ),
            "422 name: can't be blank; size: a, b"
        );
        for body in [
            &b""[..],
            b"<html>",
            b"[]",
            br#"{"errors":"nope"}"#,
            br#"{"errors":{"nested":{"a":["b"]}}}"#,
            br#"{"error":"other shape"}"#,
        ] {
            assert_eq!(failure(500, body), "500");
        }
    }
}

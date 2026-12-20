//! Turns a command line into the HTTP request it stands for.

use crate::{
    args::Args,
    commands::{Body, Method, Operation},
    output::Error,
};
use std::io::Read;

/// Every API path starts with this.
#[cfg(not(test))]
pub const PREFIX: &str = crate::APP.api_prefix;
#[cfg(test)]
pub const PREFIX: &str = crate::config::AppConfig::default().api_prefix;

#[derive(Clone, Debug)]
pub struct Request {
    pub method: Method,
    /// From the server root, with the query string when there is one.
    pub path: String,
    pub body: Option<Vec<u8>>,
    pub requires_api_key: bool,
    pub account_scoped: bool,
    /// Explicit override of the configured target account slug.
    pub account: Option<String>,
}

/// The request for a table operation. The first positional argument is the
/// operation's name; the ones after it fill the path's parameters in order.
pub fn build(operation: &Operation, args: &Args<'_>) -> Result<Request, Error> {
    build_with_prefix(operation, args, PREFIX)
}

pub(crate) fn build_with_prefix(
    operation: &Operation,
    args: &Args<'_>,
    prefix: &str,
) -> Result<Request, Error> {
    let mut path = String::from(operation.api_prefix.unwrap_or(prefix));
    let mut index = 1;
    for segment in operation.path.split('/').skip(1) {
        path.push('/');
        match segment.strip_prefix('{').and_then(|s| s.strip_suffix('}')) {
            Some(parameter) => {
                let id = args
                    .positional(index)
                    .filter(|id| !id.is_empty())
                    .ok_or_else(|| format!("{parameter} required."))?;
                path.push_str(&encode(id));
                index += 1;
            }
            None => path.push_str(segment),
        }
    }
    let query = if operation.query {
        args.flag("--query")
    } else {
        None
    };
    add_query(&mut path, query);
    let body = match (operation.body, args.flag("--body")) {
        (Body::None, _) | (Body::Optional, None) => None,
        (Body::Required, None) => return Err("--body is required.".into()),
        (_, Some(value)) => Some(read_body(value)?),
    };
    let account = if operation.accepts("--account") {
        account_flag(args)?
    } else {
        None
    };
    Ok(Request {
        method: operation.method,
        path,
        body,
        requires_api_key: operation.requires_api_key,
        account_scoped: operation.accepts("--account"),
        account,
    })
}

/// The request for `api <method> <path>`.
pub fn raw(args: &Args<'_>) -> Result<Request, Error> {
    raw_with_prefix(args, PREFIX)
}

pub(crate) fn raw_with_prefix(args: &Args<'_>, prefix: &str) -> Result<Request, Error> {
    let (Some(method), Some(path)) = (args.positional(0), args.positional(1)) else {
        return Err(format!(
            "Usage: {} api <method> <path> [--account <slug>] [--body <json>] [--query <query>]",
            crate::NAME
        )
        .into());
    };
    let method = Method::ALL
        .into_iter()
        .find(|m| m.as_str().eq_ignore_ascii_case(method))
        .ok_or_else(|| format!("Unknown method: {method}. Use GET, POST, PUT, PATCH or DELETE."))?;
    if !path.starts_with('/') {
        return Err("the path must start with '/'.".into());
    }
    // A path may be given with or without the prefix.
    let rest = match path.strip_prefix(prefix) {
        Some(rest) if rest.is_empty() || rest.starts_with('/') => rest,
        _ => path,
    };
    let mut path = format!("{prefix}{rest}");
    add_query(&mut path, args.flag("--query"));
    let account = account_flag(args)?;
    Ok(Request {
        method,
        path,
        body: args.flag("--body").map(read_body).transpose()?,
        requires_api_key: true,
        account_scoped: account.is_some(),
        account,
    })
}

fn account_flag(args: &Args<'_>) -> Result<Option<String>, Error> {
    match args.flag("--account") {
        None => Ok(None),
        Some(value) if value.trim().is_empty() => {
            Err("--account requires a non-empty slug.".into())
        }
        Some(value) => Ok(Some(value.to_owned())),
    }
}

/// Adds `query` to `path`, which may already carry a query string.
fn add_query(path: &mut String, query: Option<&str>) {
    let query = query.unwrap_or("").trim_start_matches('?');
    if query.is_empty() {
        return;
    }
    match path.find('?') {
        None => path.push('?'),
        Some(start) if start + 1 == path.len() => {}
        Some(_) => path.push('&'),
    }
    path.push_str(query);
}

/// Percent-encodes an ID so it stays one path segment whatever it holds.
/// Dots are encoded too, so `..` can never be read as "the parent path".
fn encode(id: &str) -> String {
    let mut encoded = String::with_capacity(id.len());
    for byte in id.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'~') {
            encoded.push(byte as char);
        } else {
            encoded.push_str(&format!("%{byte:02X}"));
        }
    }
    encoded
}

/// The bytes of a `--body` value: `@<path>` reads a file, `-` reads standard
/// input, and anything else is the JSON itself. They must be valid JSON, and
/// are sent exactly as given.
fn read_body(value: &str) -> Result<Vec<u8>, Error> {
    let bytes = if value == "-" {
        let mut bytes = Vec::new();
        std::io::stdin().lock().read_to_end(&mut bytes)?;
        bytes
    } else if let Some(path) = value.strip_prefix('@') {
        std::fs::read(path).map_err(|e| format!("could not read {path}: {e}"))?
    } else {
        value.as_bytes().to_vec()
    };
    serde_json::from_slice::<serde_json::Value>(&bytes)
        .map_err(|e| format!("--body is not valid JSON: {e}"))?;
    Ok(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        args::strings,
        commands::{Method::*, op},
    };

    fn message<T: std::fmt::Debug>(result: Result<T, Error>) -> String {
        match result {
            Err(Error::Message(message)) => message,
            other => panic!("expected an error message, got {other:?}"),
        }
    }

    #[test]
    fn a_plain_get_has_the_prefixed_path_and_no_body() {
        let argv = strings(&["get"]);
        let r = build(&op("get", Get, "/me"), &Args::parse(&argv)).unwrap();
        assert_eq!(r.method, Get);
        assert_eq!(r.path, "/api/v1/me");
        assert_eq!(r.body, None);
        assert!(r.requires_api_key);
    }

    #[test]
    fn a_public_operation_needs_no_key() {
        let argv = strings(&[]);
        let r = build(&op("get", Get, "/openapi").public(), &Args::parse(&argv)).unwrap();
        assert!(!r.requires_api_key);
    }

    #[test]
    fn ids_fill_path_parameters_in_order_and_are_percent_encoded() {
        let o = op("get", Get, "/widgets/{id}/parts/{part_id}");
        let argv = strings(&["get", "a/b c", "é"]);
        let r = build(&o, &Args::parse(&argv)).unwrap();
        assert_eq!(r.path, "/api/v1/widgets/a%2Fb%20c/parts/%C3%A9");
        let argv = strings(&["get", "..", "a?b#c%d"]);
        let r = build(&o, &Args::parse(&argv)).unwrap();
        assert_eq!(r.path, "/api/v1/widgets/%2E%2E/parts/a%3Fb%23c%25d");
    }

    #[test]
    fn a_missing_or_empty_id_names_the_parameter() {
        let o = op("get", Get, "/widgets/{id}");
        let argv = strings(&["get"]);
        assert_eq!(message(build(&o, &Args::parse(&argv))), "id required.");
        let argv = strings(&["get", ""]);
        assert_eq!(message(build(&o, &Args::parse(&argv))), "id required.");
    }

    #[test]
    fn query_is_appended_without_a_leading_question_mark() {
        let o = op("list", Get, "/widgets").query();
        let argv = strings(&["list", "--query", "?limit=5"]);
        let r = build(&o, &Args::parse(&argv)).unwrap();
        assert_eq!(r.path, "/api/v1/widgets?limit=5");
        let argv = strings(&["list", "--query="]);
        let r = build(&o, &Args::parse(&argv)).unwrap();
        assert_eq!(r.path, "/api/v1/widgets");
    }

    #[test]
    fn a_required_body_must_be_given() {
        let argv = strings(&["create"]);
        let result = build(&op("create", Post, "/widgets").body(), &Args::parse(&argv));
        assert_eq!(message(result), "--body is required.");
    }

    #[test]
    fn an_optional_body_may_be_omitted() {
        let o = op("run", Post, "/widgets/run").optional_body();
        let argv = strings(&["run"]);
        assert_eq!(build(&o, &Args::parse(&argv)).unwrap().body, None);
    }

    #[test]
    fn a_body_is_sent_as_written() {
        let argv = strings(&["create", "--body", r#"{"name": "x"}"#]);
        let r = build(&op("create", Post, "/widgets").body(), &Args::parse(&argv)).unwrap();
        assert_eq!(r.body.as_deref(), Some(br#"{"name": "x"}"#.as_slice()));
    }

    #[test]
    fn a_body_is_read_from_a_file_with_an_at_sign() {
        let file = tempfile::NamedTempFile::new().unwrap();
        std::fs::write(file.path(), br#"{"name":"x"}"#).unwrap();
        let argv = strings(&["create", &format!("--body=@{}", file.path().display())]);
        let r = build(&op("create", Post, "/widgets").body(), &Args::parse(&argv)).unwrap();
        assert_eq!(r.body.as_deref(), Some(br#"{"name":"x"}"#.as_slice()));
        let argv = strings(&["create", "--body", "@/no/such/file.json"]);
        let result = build(&op("create", Post, "/widgets").body(), &Args::parse(&argv));
        assert!(message(result).starts_with("could not read /no/such/file.json:"));
    }

    #[test]
    fn a_body_that_is_not_json_is_rejected() {
        let argv = strings(&["create", "--body", "{nope"]);
        let result = build(&op("create", Post, "/widgets").body(), &Args::parse(&argv));
        assert!(message(result).starts_with("--body is not valid JSON:"));
    }

    #[test]
    fn raw_requests_accept_any_method_case_and_an_optional_prefix() {
        let argv = strings(&["get", "/me"]);
        let r = raw(&Args::parse(&argv)).unwrap();
        assert_eq!(
            (r.method, r.path.as_str(), r.body),
            (Get, "/api/v1/me", None)
        );
        assert!(r.requires_api_key);
        let argv = strings(&[
            "PATCH",
            "/api/v1/widgets/1",
            "--body",
            "{}",
            "--query",
            "a=1",
        ]);
        let r = raw(&Args::parse(&argv)).unwrap();
        assert_eq!(
            (r.method, r.path.as_str()),
            (Patch, "/api/v1/widgets/1?a=1")
        );
        assert_eq!(r.body.as_deref(), Some(b"{}".as_slice()));
        // Only a whole leading segment is the prefix.
        let argv = strings(&["GET", "/api/v10"]);
        assert_eq!(raw(&Args::parse(&argv)).unwrap().path, "/api/v1/api/v10");
    }

    #[test]
    fn a_query_is_joined_to_one_already_in_the_path() {
        let argv = strings(&["GET", "/widgets?x=1", "--query", "y=2"]);
        assert_eq!(
            raw(&Args::parse(&argv)).unwrap().path,
            "/api/v1/widgets?x=1&y=2"
        );
        let argv = strings(&["GET", "/widgets?", "--query", "?y=2"]);
        assert_eq!(
            raw(&Args::parse(&argv)).unwrap().path,
            "/api/v1/widgets?y=2"
        );
    }

    #[test]
    fn raw_requests_reject_unknown_methods_and_relative_paths() {
        let argv = strings(&["FETCH", "/me"]);
        assert_eq!(
            message(raw(&Args::parse(&argv))),
            "Unknown method: FETCH. Use GET, POST, PUT, PATCH or DELETE."
        );
        let argv = strings(&["GET", "me"]);
        assert_eq!(
            message(raw(&Args::parse(&argv))),
            "the path must start with '/'."
        );
        let argv = strings(&["GET"]);
        assert!(
            message(raw(&Args::parse(&argv)))
                .starts_with(&format!("Usage: {} api <method> <path>", crate::NAME))
        );
    }
}

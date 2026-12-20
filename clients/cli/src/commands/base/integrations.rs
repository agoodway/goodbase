use crate::{
    commands::{Args, CliError, CommandContext, CommandOutput, FlagKind, FlagSpec},
    config, format,
    request::Request,
};
use serde::Deserialize;
use serde_json::Value;
use std::fmt::Write;

pub const FLAGS: &[FlagSpec] = &[FlagSpec {
    name: "--browser-link",
    kind: FlagKind::Switch,
    required: false,
    repeatable: false,
    help: "Print available Goodbase links",
}];

fn unsupported(ctx: &CommandContext, args: &Args) -> bool {
    let request = Request {
        method: ctx.request.method,
        path: format!("{}/openapi", crate::APP.api_prefix),
        body: None,
        requires_api_key: false,
        account_scoped: false,
        account: None,
    };
    let Ok(body) = ctx.client.execute(&request, args) else {
        return false;
    };
    providers_absent(&body)
}

fn providers_absent(body: &[u8]) -> bool {
    let Ok(spec) = serde_json::from_slice::<Value>(body) else {
        return false;
    };
    spec["openapi"]
        .as_str()
        .is_some_and(|v| v.starts_with("3."))
        && spec["paths"].as_object().is_some_and(|paths| {
            !paths.contains_key("/api/v1/integrations/providers")
                && !paths
                    .values()
                    .any(|item| item["get"]["operationId"] == "listIntegrationProviders")
        })
}

fn browser_link(base: &str, path: &str) -> Option<String> {
    let origin = base.parse::<ureq::http::Uri>().ok()?;
    let authority = origin.authority()?.as_str();
    if !matches!(origin.scheme_str(), Some("http" | "https"))
        || (origin.scheme_str() == Some("http")
            && !matches!(origin.host(), Some("localhost" | "127.0.0.1" | "[::1]")))
        || authority.contains(['@', '\\'])
        || origin.path() != "/"
        || origin.query().is_some()
    {
        return None;
    }
    Some(format!("{}{path}", base.trim_end_matches('/')))
}

fn valid_path(path: &str, slug: &str, selected: Option<&str>) -> Option<()> {
    let (account, provider) = path.strip_prefix("/integrations/")?.split_once('/')?;
    if selected.is_some_and(|expected| expected != account)
        || provider != slug
        || ![account, provider].iter().all(|s| {
            !s.is_empty()
                && s.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
        })
    {
        return None;
    }
    Some(())
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Data<T> {
    data: T,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Provider {
    slug: String,
    name: String,
    connected: bool,
    browser_path: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct History {
    data: Vec<Connection>,
    next_after_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Connection {
    id: String,
    provider: String,
    status: String,
    expires_at: Option<String>,
    health: Health,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Health {
    outcome: String,
    observed_at: Option<String>,
    next_retry_at: Option<String>,
}

fn decode<T: serde::de::DeserializeOwned>(body: &[u8]) -> Result<T, CliError> {
    serde_json::from_slice(body).map_err(|_| "Invalid integration response.".into())
}

fn field(value: &str) -> String {
    value.chars().filter(|c| !c.is_control()).collect()
}

fn time(value: Option<String>) -> String {
    field(value.as_deref().unwrap_or("-"))
}

pub fn read(ctx: &CommandContext, args: &Args) -> Result<CommandOutput, CliError> {
    if let Some(id) = args.positional(1)
        && (id.starts_with(['0', '+']) || !matches!(id.parse::<i64>(), Ok(1..)))
    {
        return Err("Expected a positive decimal connection ID.".into());
    }
    let body = match ctx.client.execute(&ctx.request, args) {
        Err(CliError::Message(ref msg))
            if msg.split_whitespace().next() == Some("404") && unsupported(ctx, args) =>
        {
            return Err("Integrations are unsupported on this server.".into());
        }
        Err(CliError::Message(ref msg))
            if let Some(status @ 300..=599) = msg
                .split_whitespace()
                .next()
                .and_then(|s| s.parse::<u16>().ok()) =>
        {
            return Err(format!("{status} Integration request failed.").into());
        }
        result => result?,
    };
    let mut out = String::new();
    if ctx.operation.name == "providers" {
        let providers: Data<Vec<Provider>> = decode(&body)?;
        let server = config::resolve(args)?;
        for row in providers.data {
            let path = row
                .browser_path
                .as_deref()
                .filter(|p| valid_path(p, &row.slug, server.account.as_deref()).is_some());
            if args.json() && row.browser_path.is_some() && path.is_none() {
                return Err("Invalid browser path.".into());
            }
            writeln!(
                out,
                "{}  {}  connected={}",
                field(&row.slug),
                field(&row.name),
                row.connected
            )
            .unwrap();
            if args.switch("--browser-link") {
                if let Some(link) = path.and_then(|p| browser_link(&server.base_url, p)) {
                    writeln!(out, "  Open in Goodbase and verify the account: {link}").unwrap();
                } else {
                    out.push_str("  Sign in to Goodbase to check integration settings.\n");
                }
            }
        }
    } else {
        let page = if ctx.operation.name == "show" {
            History {
                data: vec![decode::<Data<Connection>>(&body)?.data],
                next_after_id: None,
            }
        } else {
            decode(&body)?
        };
        for row in page.data {
            writeln!(
                out,
                "{}  {}  {}  expires={}  health={}  observed={}  next_retry={}",
                field(&row.id),
                field(&row.provider),
                field(&row.status),
                time(row.expires_at),
                field(&row.health.outcome),
                time(row.health.observed_at),
                time(row.health.next_retry_at)
            )
            .unwrap();
        }
        if let Some(cursor) = page.next_after_id {
            writeln!(out, "Next page: after_id={}", field(&cursor)).unwrap();
        }
    }
    if args.json() {
        return Ok(format::render(None, &body, true)?.into_bytes());
    }
    if out.is_empty() {
        out.push_str("No results.\n")
    }
    Ok(out.into_bytes())
}

#[test]
fn only_confirmed_absence_changes_a_not_found_error() {
    assert!(providers_absent(br#"{"openapi":"3.0.0","paths":{}}"#));
    assert!(!providers_absent(br#"{"openapi":"3.0.0","paths":{"/api/v1/integrations/providers":{"get":{"operationId":"listIntegrationProviders"}}}}"#));
    assert!(!providers_absent(br#"{"errors":{"detail":"Unavailable"}}"#));
    assert!(!providers_absent(b""));
}

//! Turns a successful response into what the CLI prints.

use crate::{commands::View, output::Error};
use serde_json::Value;

/// With `json`, the body exactly as the API sent it. Otherwise the
/// operation's view of it, or indented JSON when it has no view. A body that
/// is not JSON is printed as it is. The result ends in one newline, unless
/// there is nothing to print.
pub fn render(view: Option<View>, body: &[u8], json: bool) -> Result<String, Error> {
    let parsed = if json {
        None
    } else {
        serde_json::from_slice::<Value>(body).ok()
    };
    let mut text = match (parsed, view) {
        (Some(value), Some(view)) => view(&value),
        (Some(value), None) => serde_json::to_string_pretty(&value).map_err(|e| e.to_string())?,
        (None, _) => String::from_utf8_lossy(body).into_owned(),
    };
    text.truncate(text.trim_end_matches(['\n', '\r']).len());
    if !text.is_empty() {
        text.push('\n');
    }
    Ok(text)
}

/// The string at `path` under `value`, or `-`.
pub fn text<'a>(value: &'a Value, path: &[&str]) -> &'a str {
    path.iter()
        .try_fold(value, |value, key| value.get(key))
        .and_then(Value::as_str)
        .unwrap_or("-")
}

/// The strings in a JSON array, joined with ", ", or "-" when there are none.
pub fn list(value: &Value) -> String {
    let items: Vec<&str> = value
        .as_array()
        .map(|list| list.iter().filter_map(Value::as_str).collect())
        .unwrap_or_default();
    if items.is_empty() {
        "-".into()
    } else {
        items.join(", ")
    }
}

/// Aligned label/value lines for detail views.
pub fn kv(items: &[(&str, &str)]) -> String {
    let width = items
        .iter()
        .map(|(name, _)| name.chars().count())
        .max()
        .unwrap_or(0)
        + 1;
    items
        .iter()
        .map(|(name, value)| format!("{:<width$} {value}\n", format!("{name}:")))
        .collect()
}

/// `me`: who the credential acts as, and with what access.
pub fn me(response: &Value) -> String {
    let data = &response["data"];
    let credential = &data["credential"];
    let service = text(data, &["principal_kind"]) == "service_account";
    let account = format!(
        "{} ({})",
        text(data, &["account", "name"]),
        text(data, &["account", "slug"])
    );
    let (scopes, permissions) = (list(&credential["scopes"]), list(&data["permissions"]));
    let mut rows = vec![
        ("Principal", text(data, &["principal_kind"])),
        if service {
            ("Service account", text(data, &["service_account", "name"]))
        } else {
            ("User", text(data, &["user", "email"]))
        },
        ("Account", &account),
        ("Credential", text(credential, &["name"])),
        ("Kind", text(credential, &["kind"])),
    ];
    if let Some(grant) = credential["grant_id"].as_str() {
        rows.push(("Grant ID", grant));
    }
    rows.extend([
        ("Scopes", scopes.as_str()),
        (
            "Expires",
            credential["expires_at"].as_str().unwrap_or("never"),
        ),
        ("Owner", yes_no(&data["owner"])),
        ("Permissions", &permissions),
    ]);
    kv(&rows)
}

/// `service-accounts credential create`: the only time the key, or the OAuth
/// client's secret, is shown.
pub fn service_account_key(response: &Value) -> String {
    let data = &response["data"];
    let scopes = list(&data["credential"]["scopes"]);
    if data["client_secret"].is_string() {
        let mut out = kv(&[
            ("ID", text(data, &["credential", "id"])),
            ("Name", text(data, &["credential", "name"])),
            ("Scopes", &scopes),
            (
                "Expires",
                data["credential"]["expires_at"].as_str().unwrap_or("never"),
            ),
            ("Client ID", text(data, &["client_id"])),
            ("Client secret", text(data, &["client_secret"])),
        ]);
        out.push_str("\nSave the client secret now. It is not shown again.\n");
        return out;
    }
    let mut out = kv(&[
        ("ID", text(data, &["credential", "id"])),
        ("Name", text(data, &["credential", "name"])),
        ("Scopes", &scopes),
        ("Expires", text(data, &["credential", "expires_at"])),
        ("Key", text(data, &["token"])),
    ]);
    out.push_str("\nSave the key now. It is not shown again.\n");
    out
}

/// `service-accounts credential list`.
pub fn service_account_keys(response: &Value) -> String {
    let rows: Vec<Vec<String>> = response["data"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|credential| {
            vec![
                text(credential, &["id"]).into(),
                text(credential, &["name"]).into(),
                text(credential, &["kind"]).into(),
                text(credential, &["status"]).into(),
                text(credential, &["secret_prefix"]).into(),
                list(&credential["scopes"]),
                text(credential, &["expires_at"]).into(),
                text(credential, &["last_used_at"]).into(),
            ]
        })
        .collect();
    if rows.is_empty() {
        return "No credentials.\n".into();
    }
    table(
        &[
            "ID",
            "NAME",
            "KIND",
            "STATUS",
            "PREFIX",
            "SCOPES",
            "EXPIRES",
            "LAST USED",
        ],
        &rows,
    )
}

/// `service-accounts list`.
pub fn service_accounts(response: &Value) -> String {
    let rows: Vec<Vec<String>> = response["data"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|account| {
            vec![
                text(account, &["id"]).into(),
                text(account, &["name"]).into(),
                text(account, &["status"]).into(),
                text(account, &["purpose"]).into(),
            ]
        })
        .collect();
    let mut out = if rows.is_empty() {
        "No service accounts.\n".to_owned()
    } else {
        table(&["ID", "NAME", "STATUS", "PURPOSE"], &rows)
    };
    if let Some(after) = response["next_after"].as_str() {
        out.push_str(&format!("\nMore: --query 'after={after}'\n"));
    }
    out
}

/// One service account. Changes to it need its lock version.
pub fn service_account(response: &Value) -> String {
    let data = &response["data"];
    let cap = match data["daily_usd_cents"].as_i64() {
        Some(cents) => format!("{cents} cents a day"),
        None => "-".into(),
    };
    let (assigned, internal, external) = (
        list(&data["assigned_permissions"]),
        list(&data["effective_permissions"]),
        list(&data["external_effective_permissions"]),
    );
    let version = data["lock_version"]
        .as_i64()
        .map_or_else(|| "-".into(), |v| v.to_string());
    kv(&[
        ("ID", text(data, &["id"])),
        ("Name", text(data, &["name"])),
        ("Purpose", text(data, &["purpose"])),
        ("Status", text(data, &["status"])),
        ("Reason", text(data, &["reason"])),
        ("Spending cap", &cap),
        ("Assigned", &assigned),
        ("With credentials", &external),
        ("In background work", &internal),
        ("Lock version", &version),
    ])
}

/// Rows under a header, each column as wide as its widest cell, two spaces
/// apart. The last column is not padded.
pub fn table(header: &[&str], rows: &[Vec<String>]) -> String {
    let mut widths: Vec<usize> = header.iter().map(|h| h.chars().count()).collect();
    for row in rows {
        for (width, cell) in widths.iter_mut().zip(row) {
            *width = (*width).max(cell.chars().count());
        }
    }
    let line = |cells: Vec<&str>| {
        let last = cells.len() - 1;
        let mut out = String::new();
        for (i, cell) in cells.into_iter().enumerate() {
            if i == last {
                out.push_str(cell);
            } else {
                out.push_str(&format!("{cell:<width$}  ", width = widths[i]));
            }
        }
        out.truncate(out.trim_end().len());
        out.push('\n');
        out
    };
    let mut out = line(header.to_vec());
    for row in rows {
        out.push_str(&line(row.iter().map(String::as_str).collect()));
    }
    out
}

/// `notifications list`: one line each, unread marked with `*`.
pub fn notifications(response: &Value) -> String {
    let items = response["data"].as_array().cloned().unwrap_or_default();
    if items.is_empty() {
        return "No notifications.\n".into();
    }
    let rows: Vec<Vec<String>> = items
        .iter()
        .map(|n| {
            vec![
                if n["read_at"].is_null() { "*" } else { "" }.into(),
                text(n, &["inserted_at"]).into(),
                text(n, &["kind"]).into(),
                text(n, &["title"]).into(),
            ]
        })
        .collect();
    let mut out = table(&["", "TIME", "KIND", "TITLE"], &rows);
    if let Some(after) = response["next_after"].as_str() {
        out.push_str(&format!("\nMore: --query 'after={after}'\n"));
    }
    out
}

/// `search resources`: each resource the credential may use and how.
pub fn search_resources(response: &Value) -> String {
    let rows: Vec<Vec<String>> = response["data"]
        .as_array()
        .cloned()
        .unwrap_or_default()
        .iter()
        .map(|r| {
            let names = |key: &str| match &r[key] {
                Value::Array(items) => items
                    .iter()
                    .filter_map(Value::as_str)
                    .collect::<Vec<_>>()
                    .join(", "),
                Value::Object(map) => map.keys().cloned().collect::<Vec<_>>().join(", "),
                _ => String::new(),
            };
            vec![
                text(r, &["name"]).into(),
                text(r, &["label"]).into(),
                names("operations"),
                names("filters"),
            ]
        })
        .collect();
    let mut out = if rows.is_empty() {
        "No searchable resources.\n".to_string()
    } else {
        table(&["NAME", "LABEL", "OPERATIONS", "FILTERS"], &rows)
    };
    if let Some(limits) = response["limits"].as_object() {
        out.push_str("\nLimits:\n");
        for (name, value) in limits {
            out.push_str(&format!("  {name}: {value}\n"));
        }
    }
    out
}

/// `search query`, `suggest` and `resolve`: hits in order, then how to continue.
pub fn search_results(response: &Value) -> String {
    let items = response["data"].as_array().cloned().unwrap_or_default();
    let mut out = if items.is_empty() {
        "No results.\n".to_string()
    } else {
        let rows: Vec<Vec<String>> = items
            .iter()
            .map(|hit| {
                vec![
                    text(hit, &["resource"]).into(),
                    text(hit, &["id"]).into(),
                    text(hit, &["title"]).into(),
                    text(hit, &["subtitle"]).into(),
                ]
            })
            .collect();
        table(&["RESOURCE", "ID", "TITLE", "SUBTITLE"], &rows)
    };
    if let Some(after) = response["next_after"].as_str() {
        out.push_str(&format!(
            "\nMore: add \"after\": \"{after}\" to the same body\n"
        ));
    }
    for group in response["groups"].as_array().into_iter().flatten() {
        let resource = text(group, &["resource"]);
        if let Some(after) = group["next_after"].as_str() {
            out.push_str(&format!(
                "\nMore {resource}: add \"group\": \"{resource}\", \"after\": \"{after}\"\n"
            ));
        } else if let Some(retry) = group["retry_after"].as_str() {
            let reason = text(group, &["reason"]);
            out.push_str(&format!(
                "\n{resource} failed ({reason}). Retry: add \"group\": \"{resource}\", \"after\": \"{retry}\"\n"
            ));
        }
    }
    out
}

/// `notification-kinds list`: each kind, whether you receive it, and its defaults.
pub fn notification_kinds(response: &Value) -> String {
    let rows: Vec<Vec<String>> = response["data"]
        .as_array()
        .map(|kinds| {
            kinds
                .iter()
                .map(|k| {
                    vec![
                        text(k, &["name"]).into(),
                        yes_no(&k["allowed"]).into(),
                        text(k, &["defaults", "in_app"]).into(),
                        text(k, &["defaults", "email"]).into(),
                        text(k, &["defaults", "push"]).into(),
                        text(k, &["label"]).into(),
                    ]
                })
                .collect()
        })
        .unwrap_or_default();
    table(
        &["KIND", "ALLOWED", "IN APP", "EMAIL", "PUSH", "LABEL"],
        &rows,
    )
}

/// `notification-preferences get|set`: each kind's delivery per channel;
/// an override of the default is marked with `*`.
pub fn notification_preferences(response: &Value) -> String {
    let delivery = |entry: &Value| {
        let marker = if entry["source"].as_str() == Some("override") {
            "*"
        } else {
            ""
        };
        format!("{}{marker}", text(entry, &["delivery"]))
    };
    let rows: Vec<Vec<String>> = response["data"]
        .as_array()
        .map(|prefs| {
            prefs
                .iter()
                .map(|p| {
                    vec![
                        text(p, &["kind"]).into(),
                        yes_no(&p["allowed"]).into(),
                        delivery(&p["in_app"]),
                        delivery(&p["email"]),
                        delivery(&p["push"]),
                    ]
                })
                .collect()
        })
        .unwrap_or_default();
    let mut out = table(&["KIND", "ALLOWED", "IN APP", "EMAIL", "PUSH"], &rows);
    out.push_str("\n* your setting; the rest are defaults\n");
    out
}

/// `preferences get|set`: your personal preferences and resolved time zone.
pub fn preferences(response: &Value) -> String {
    let data = &response["data"];
    let personal = data["time_zone"].as_str().unwrap_or("(account default)");
    format!(
        "Time zone:  {personal}\nEffective:  {}\n",
        text(data, &["effective_time_zone"]),
    )
}

/// `account-settings get|set`: the account's default settings.
pub fn account_settings(response: &Value) -> String {
    let data = &response["data"];
    format!("Time zone:  {}\n", text(data, &["time_zone"]))
}

/// `notification-digest get|set`: whether digests are on, when they are
/// sent, and the next send time in UTC.
pub fn notification_digest(response: &Value) -> String {
    const WEEKDAYS: [&str; 7] = [
        "Monday",
        "Tuesday",
        "Wednesday",
        "Thursday",
        "Friday",
        "Saturday",
        "Sunday",
    ];
    let digest = &response["data"];
    let status = match (digest["active"].as_bool(), digest["enabled"].as_bool()) {
        (Some(false), _) => "not active (the default, until you save one)",
        (_, Some(true)) => "on",
        _ => "off",
    };
    let cadence = match text(digest, &["cadence"]) {
        "weekly" => {
            let day = digest["weekday"]
                .as_u64()
                .and_then(|d| WEEKDAYS.get((d as usize).wrapping_sub(1)))
                .copied()
                .unwrap_or("?");
            format!("weekly on {day}")
        }
        other => other.to_string(),
    };
    format!(
        "Digest:     {status}\nSchedule:   {cadence} at {} ({})\nNext send:  {}\n",
        text(digest, &["send_time"]),
        text(digest, &["time_zone"]),
        text(digest, &["next_send_at"]),
    )
}

/// `files list`: one line per file, newest first, with a cursor hint when more exist.
pub fn files(response: &Value) -> String {
    let items = response["data"].as_array().cloned().unwrap_or_default();
    if items.is_empty() {
        return "No files.\n".into();
    }
    let rows: Vec<Vec<String>> = items
        .iter()
        .map(|f| {
            vec![
                text(f, &["id"]).into(),
                format_bytes(f["byte_size"].as_u64()),
                text(f, &["uploader"]).into(),
                text(f, &["content_type"]).into(),
                text(f, &["filename"]).into(),
            ]
        })
        .collect();
    let mut out = table(&["ID", "SIZE", "UPLOADER", "TYPE", "FILENAME"], &rows);
    if let Some(after) = response["next_after"].as_str() {
        out.push_str(&format!("\nMore: --query 'after={after}'\n"));
    }
    out
}

/// `files get|create|confirm`: metadata for one stored file.
pub fn file(response: &Value) -> String {
    let f = &response["data"];
    let mut out = format!(
        "Filename:    {}\n\
         ID:          {}\n\
         Uploader:    {}\n\
         Status:      {}\n\
         Type:        {}\n\
         Size:        {}\n\
         Visibility:  {}\n\
         Provider:    {}\n\
         Uploaded:    {}\n",
        text(f, &["filename"]),
        text(f, &["id"]),
        text(f, &["uploader"]),
        text(f, &["status"]),
        text(f, &["content_type"]),
        format_bytes(f["byte_size"].as_u64()),
        text(f, &["visibility"]),
        text(f, &["storage_provider"]),
        text(f, &["inserted_at"]),
    );
    if let Some(etag) = f["etag"].as_str() {
        out.push_str(&format!("ETag:        {etag}\n"));
    }
    if let Some(sha) = f["checksum_sha256"].as_str() {
        out.push_str(&format!("SHA-256:     {sha}\n"));
    }
    out
}

/// `files url`: signed download or view URL for one file.
pub fn file_url(response: &Value) -> String {
    let data = &response["data"];
    let expires = match data["expires_in"].as_u64() {
        Some(secs) => format!("{secs}s"),
        None => "never".into(),
    };
    format!(
        "URL:          {}\nDisposition:  {}\nExpires in:   {expires}\n",
        text(data, &["url"]),
        text(data, &["disposition"]),
    )
}

/// `files presign`: reserved file ID and presigned PUT target.
pub fn file_presign(response: &Value) -> String {
    let data = &response["data"];
    let file = &data["file"];
    let upload = &data["upload"];
    let expires = match upload["expires_in"].as_u64() {
        Some(secs) => format!("{secs}s"),
        None => "-".into(),
    };
    let mut out = format!(
        "File ID:     {}\n\
         Method:      {}\n\
         URL:         {}\n\
         Expires in:  {expires}\n",
        text(file, &["id"]),
        text(upload, &["method"]),
        text(upload, &["url"]),
    );
    if let Some(headers) = upload["headers"].as_object()
        && !headers.is_empty()
    {
        let mut pairs: Vec<(&str, &str)> = headers
            .iter()
            .filter_map(|(k, v)| Some((k.as_str(), v.as_str()?)))
            .collect();
        pairs.sort_unstable_by_key(|(k, _)| *k);
        for (name, value) in pairs {
            out.push_str(&format!("Header:      {name}: {value}\n"));
        }
    }
    out
}

pub fn format_bytes(bytes: Option<u64>) -> String {
    let Some(b) = bytes else {
        return "-".into();
    };
    const KB: f64 = 1000.0;
    const MB: f64 = 1_000_000.0;
    const GB: f64 = 1_000_000_000.0;
    let bf = b as f64;
    if bf >= GB {
        format!("{:.1} GB", bf / GB)
    } else if bf >= MB {
        format!("{:.1} MB", bf / MB)
    } else if bf >= KB {
        format!("{:.1} KB", bf / KB)
    } else {
        format!("{b} B")
    }
}

pub fn yes_no(value: &Value) -> &'static str {
    if value.as_bool() == Some(true) {
        "yes"
    } else {
        "no"
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_body_with_no_view_is_pretty_printed_and_non_json_passes_through() {
        assert_eq!(
            render(None, br#"{"a":1}"#, false).unwrap(),
            "{\n  \"a\": 1\n}\n"
        );
        assert_eq!(render(None, b"plain", false).unwrap(), "plain\n");
        assert_eq!(render(None, b"", false).unwrap(), "");
    }

    #[test]
    fn json_output_is_the_body_unchanged_with_one_trailing_newline() {
        fn view(_: &Value) -> String {
            "view".into()
        }
        assert_eq!(
            render(Some(view), br#"{"a": 1}"#, true).unwrap(),
            "{\"a\": 1}\n"
        );
        assert_eq!(
            render(Some(view), b"{\"a\": 1}\n\n", true).unwrap(),
            "{\"a\": 1}\n"
        );
        assert_eq!(render(Some(view), br#"{"a": 1}"#, false).unwrap(), "view\n");
        assert_eq!(
            render(Some(view), b"not json", false).unwrap(),
            "not json\n"
        );
    }
}

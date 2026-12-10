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
fn text<'a>(value: &'a Value, path: &[&str]) -> &'a str {
    path.iter()
        .try_fold(value, |value, key| value.get(key))
        .and_then(Value::as_str)
        .unwrap_or("-")
}

/// The strings in a JSON array, joined with ", ", or "-" when there are none.
fn list(value: &Value) -> String {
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

/// `me`: who the API key acts as.
pub fn me(response: &Value) -> String {
    let data = &response["data"];
    let permissions = list(&data["permissions"]);
    format!(
        "User:        {}\n\
         Account:     {} ({})\n\
         API key:     {} ({})\n\
         Expires:     {}\n\
         Owner:       {}\n\
         Permissions: {permissions}\n",
        text(data, &["user", "email"]),
        text(data, &["account", "name"]),
        text(data, &["account", "slug"]),
        text(data, &["api_key", "name"]),
        list(&data["api_key"]["scopes"]),
        data["api_key"]["expires_at"].as_str().unwrap_or("never"),
        if data["owner"].as_bool() == Some(true) {
            "yes"
        } else {
            "no"
        },
    )
}

/// Rows under a header, each column as wide as its widest cell, two spaces
/// apart. The last column is not padded.
fn table(header: &[&str], rows: &[Vec<String>]) -> String {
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
                        text(k, &["label"]).into(),
                    ]
                })
                .collect()
        })
        .unwrap_or_default();
    table(&["KIND", "ALLOWED", "IN APP", "EMAIL", "LABEL"], &rows)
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
                    ]
                })
                .collect()
        })
        .unwrap_or_default();
    let mut out = table(&["KIND", "ALLOWED", "IN APP", "EMAIL"], &rows);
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

fn format_bytes(bytes: Option<u64>) -> String {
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

fn yes_no(value: &Value) -> &'static str {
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

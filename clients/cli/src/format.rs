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

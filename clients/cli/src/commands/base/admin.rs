//! Installation-wide commands for users and settings. They need an admin API key.

use crate::{
    commands::{Args, CliError, CommandContext, CommandOutput, FlagKind, FlagSpec, View},
    format::{self, kv, table, text, yes_no},
    request::{add_query, encode},
};
use serde_json::{Value, json};
use std::io::Read;

const fn value_flag(name: &'static str, help: &'static str) -> FlagSpec {
    FlagSpec {
        name,
        kind: FlagKind::Value,
        required: false,
        repeatable: false,
        help,
    }
}

pub const USER_FLAGS: &[FlagSpec] = &[
    value_flag("--search", "Part of the email, in any case"),
    value_flag("--limit", "Users per page, 1 to 100 (default 50)"),
    value_flag("--after", "Continue after the previous page"),
];

pub const SETTINGS_FLAGS: &[FlagSpec] = &[value_flag("--source", "Only this source, such as auth")];

/// Sends the request with `flags` as query parameters of the same name.
fn list(
    ctx: &CommandContext,
    args: &Args,
    flags: &[FlagSpec],
    view: View,
) -> Result<CommandOutput, CliError> {
    let mut request = ctx.request.clone();
    for flag in flags {
        if let Some(value) = args.flag(flag.name) {
            let name = flag.name.trim_start_matches('-');
            add_query(
                &mut request.path,
                Some(&format!("{name}={}", encode(value))),
            );
        }
    }
    let body = ctx.client.execute(&request, args)?;
    Ok(format::render(Some(view), &body, args.json())?.into_bytes())
}

fn send(
    ctx: &CommandContext,
    args: &Args,
    body: Value,
    view: View,
) -> Result<CommandOutput, CliError> {
    let mut request = ctx.request.clone();
    request.body = Some(body.to_string().into_bytes());
    let body = ctx.client.execute(&request, args)?;
    Ok(format::render(Some(view), &body, args.json())?.into_bytes())
}

/// The positional argument at `index`, after the operation's name.
fn argument<'a>(args: &Args<'a>, index: usize, name: &str) -> Result<&'a str, CliError> {
    args.positional(index)
        .ok_or_else(|| format!("{name} required.").into())
}

pub fn users(ctx: &CommandContext, args: &Args) -> Result<CommandOutput, CliError> {
    list(ctx, args, USER_FLAGS, user_rows)
}

pub fn settings(ctx: &CommandContext, args: &Args) -> Result<CommandOutput, CliError> {
    list(ctx, args, SETTINGS_FLAGS, setting_sources)
}

pub fn set_setting(ctx: &CommandContext, args: &Args) -> Result<CommandOutput, CliError> {
    let key = argument(args, 1, "key")?;
    let value = match argument(args, 2, "value")? {
        "-" => {
            let mut value = String::new();
            std::io::stdin().lock().read_to_string(&mut value)?;
            // `echo` and here-strings end with a newline nobody means to save.
            let line = value.strip_suffix('\n').unwrap_or(&value);
            line.strip_suffix('\r').unwrap_or(line).to_owned()
        }
        value => value.to_owned(),
    };
    send(
        ctx,
        args,
        json!({"setting_values": {key: value}}),
        changed_settings,
    )
}

pub fn reset_setting(ctx: &CommandContext, args: &Args) -> Result<CommandOutput, CliError> {
    let key = argument(args, 1, "key")?;
    send(ctx, args, json!({"reset": [key]}), changed_settings)
}

/// A setting's value on one line. Text keeps no quotes; JSON stays JSON.
fn setting_value(value: &Value) -> String {
    match value {
        Value::String(text) if text.is_empty() => "-".into(),
        Value::String(text) => text.replace(['\r', '\n'], " "),
        value => value.to_string(),
    }
}

fn setting_origin(setting: &Value) -> String {
    match setting["env"].as_str() {
        Some(env) if setting["locked"] == true => format!("locked by {env}"),
        _ => text(setting, &["origin"]).into(),
    }
}

fn setting_table<'a>(settings: impl Iterator<Item = &'a Value>) -> String {
    let rows: Vec<Vec<String>> = settings
        .map(|setting| {
            vec![
                text(setting, &["key"]).into(),
                setting_value(&setting["value"]),
                setting_origin(setting),
            ]
        })
        .collect();
    if rows.is_empty() {
        return "No settings.\n".into();
    }
    table(&["KEY", "VALUE", "FROM"], &rows)
}

fn setting_sources(response: &Value) -> String {
    setting_table(
        response["data"]
            .as_array()
            .into_iter()
            .flatten()
            .flat_map(|source| source["settings"].as_array().into_iter().flatten()),
    )
}

pub fn changed_settings(response: &Value) -> String {
    setting_table(response["data"].as_array().into_iter().flatten())
}

pub fn setting(response: &Value) -> String {
    let data = &response["data"];
    let (value, base, default, origin) = (
        setting_value(&data["value"]),
        setting_value(&data["base_value"]),
        setting_value(&data["default"]),
        setting_origin(data),
    );
    let mut rows = vec![
        ("Key", text(data, &["key"])),
        ("Label", text(data, &["label"])),
        ("Description", text(data, &["description"])),
        ("Type", text(data, &["type"])),
        ("Value", &value),
        ("From", &origin),
        ("Without override", &base),
        ("Default", &default),
    ];
    let limits: Vec<(&str, String)> = [
        ("Minimum", "min"),
        ("Maximum", "max"),
        ("Longest", "max_length"),
    ]
    .into_iter()
    .filter(|(_, field)| data[*field].is_number())
    .map(|(label, field)| (label, data[field].to_string()))
    .collect();
    rows.extend(limits.iter().map(|(label, limit)| (*label, limit.as_str())));
    let options = format::list(&data["options"]);
    if data["options"].is_array() {
        rows.push(("Options", &options));
    }
    kv(&rows)
}

fn count(value: &Value) -> String {
    value.as_u64().map_or_else(|| "-".into(), |n| n.to_string())
}

fn user_rows(response: &Value) -> String {
    let rows: Vec<Vec<String>> = response["data"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|user| {
            vec![
                text(user, &["email"]).into(),
                count(&user["account_count"]),
                yes_no(&user["superadmin"]).into(),
                yes_no(&user["confirmed"]).into(),
                text(user, &["id"]).into(),
            ]
        })
        .collect();
    if rows.is_empty() {
        return "No users.\n".into();
    }
    let mut out = table(
        &["EMAIL", "ACCOUNTS", "SUPERADMIN", "CONFIRMED", "ID"],
        &rows,
    );
    if let Some(after) = response["next_after"].as_str() {
        out.push_str(&format!("\nMore: --after {after}\n"));
    }
    out
}

pub fn user(response: &Value) -> String {
    let data = &response["data"];
    let mut out = kv(&[
        ("ID", text(data, &["id"])),
        ("Email", text(data, &["email"])),
        ("Superadmin", yes_no(&data["superadmin"])),
        ("Confirmed", text(data, &["confirmed_at"])),
        ("Created", text(data, &["inserted_at"])),
    ]);
    let rows: Vec<Vec<String>> = data["memberships"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|membership| {
            let roles: Vec<&str> = membership["roles"]
                .as_array()
                .into_iter()
                .flatten()
                .map(|role| text(role, &["name"]))
                .collect();
            vec![
                text(membership, &["account_slug"]).into(),
                text(membership, &["account_name"]).into(),
                text(membership, &["account_status"]).into(),
                if roles.is_empty() {
                    "-".into()
                } else {
                    roles.join(", ")
                },
            ]
        })
        .collect();
    out.push('\n');
    if rows.is_empty() {
        out.push_str("No accounts.\n");
    } else {
        out.push_str(&table(&["ACCOUNT", "NAME", "STATUS", "ROLES"], &rows));
    }
    out
}

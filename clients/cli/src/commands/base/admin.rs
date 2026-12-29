//! Installation-wide commands for users. They need an admin API key.

use crate::{
    commands::{Args, CliError, CommandContext, CommandOutput, FlagKind, FlagSpec},
    format::{self, kv, table, text, yes_no},
    request::{add_query, encode},
};
use serde_json::Value;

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

pub fn users(ctx: &CommandContext, args: &Args) -> Result<CommandOutput, CliError> {
    let mut request = ctx.request.clone();
    for flag in USER_FLAGS {
        if let Some(value) = args.flag(flag.name) {
            let name = flag.name.trim_start_matches('-');
            add_query(
                &mut request.path,
                Some(&format!("{name}={}", encode(value))),
            );
        }
    }
    let body = ctx.client.execute(&request, args)?;
    Ok(format::render(Some(user_rows), &body, args.json())?.into_bytes())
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

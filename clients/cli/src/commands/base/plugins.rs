use crate::{
    commands::{Args, CliError, CommandContext, CommandOutput, Operation, Resource, View},
    config::{self, Connection},
    format,
};
use serde_json::Value;
use std::io::{self, Write};

impl Resource {
    /// Check a compiled resource against the embedded product OpenAPI snapshot
    /// before passing it to the registry. A partial installation cannot expose
    /// a missing command or leave a dangling default in this static table.
    /// Bind each command name to its expected OpenAPI operation ID.
    pub fn plugin_installed(&self, snapshot: &Value, bindings: &[(&str, &str)]) -> bool {
        self.operation(self.default).is_some()
            && bindings.len() == self.operations.len()
            && self.operations.iter().all(|op| {
                let Some(&(_, expected)) = bindings.iter().find(|(name, _)| *name == op.name)
                else {
                    return false;
                };
                let prefix = op.api_prefix.unwrap_or(crate::APP.api_prefix);
                let path = format!("{prefix}{}", op.path);
                let method = op.method.as_str().to_ascii_lowercase();
                let scope = if method == "get" {
                    "api:read"
                } else {
                    "api:write"
                };
                let contract = &snapshot["paths"][path][method];
                let access = &contract["x-access"];
                !expected.is_empty()
                    && contract["operationId"] == expected
                    && access["scope"] == scope
                    && access["permission"].as_str().is_some_and(|p| !p.is_empty())
                    && op.superadmin == (access["superadmin"] == true)
                    && op.user_scoped == (access["user_scoped"] == true)
            })
    }
}

impl Operation {
    /// Bind a compiled account plugin route to the same account selection rules
    /// as plugins list/read/run. Register it in the product resource table only
    /// in builds whose OpenAPI snapshot includes the method and path.
    pub const fn plugin_member(self) -> Self {
        self.handler(member)
    }
}

fn login_command() -> String {
    format!("{} login --account <slug>", crate::NAME)
}

pub fn member(ctx: &CommandContext, args: &Args) -> Result<CommandOutput, CliError> {
    let connection = config::resolve(args)?;
    if connection.uses_api_key() && ctx.request.account.is_some() {
        return Err(format!(
            "omit --account with API keys. Sign in with '{}' to select an account.",
            login_command()
        )
        .into());
    }
    execute(ctx, args, connection, ctx.operation.view)
}

pub fn manage(ctx: &CommandContext, args: &Args) -> Result<CommandOutput, CliError> {
    let connection = config::resolve(args)?;
    if connection.uses_api_key() {
        return Err(format!(
            "plugin management requires a person's sign-in, not an API key. Run '{}'.",
            login_command()
        )
        .into());
    }
    connection.require_account()?;
    if let Some(body) = &ctx.request.body {
        let change: Value = serde_json::from_slice(body).map_err(|_| "invalid plugin change.")?;
        if change["change"] == "disable" {
            let revision = change["revision"]
                .as_u64()
                .ok_or("disable requires a non-negative revision.")?;
            writeln!(
                io::stderr().lock(),
                "Warning: disabling at revision {revision} retains configuration and data."
            )?;
        }
    }
    let view: Option<View> = match ctx.operation.name {
        "installed" => Some(inventory),
        _ => None,
    };
    execute(ctx, args, connection, view)
}

fn inventory(response: &Value) -> String {
    let Some(plugins) = response["data"].as_array() else {
        return format!("{response:#}");
    };
    let rows = plugins
        .iter()
        .map(|plugin| {
            let host = plugin["host_managed"] == true || plugin["mode"] == "installation";
            let revision = plugin["revision"].as_u64().filter(|_| !host);
            let mut actions = Vec::new();
            if plugin["mode"] == "account" && plugin["host_managed"] == false && revision.is_some()
            {
                if plugin["editable"] == true && plugin["installed"]["ready"] == true {
                    match plugin["enabled"].as_bool() {
                        Some(true) => actions.push("configure"),
                        Some(false) => actions.push("enable"),
                        None => {}
                    }
                }
                if plugin["enabled"] == true && plugin["can_disable"] == true {
                    actions.push("disable");
                }
            }
            vec![
                format::text(plugin, &["plugin_id"]).into(),
                format::text(plugin, &["status"]).into(),
                if host {
                    "host-managed"
                } else {
                    format::text(plugin, &["mode"])
                }
                .into(),
                revision.map_or_else(|| "-".into(), |r| r.to_string()),
                if actions.is_empty() {
                    "-".into()
                } else {
                    actions.join(", ")
                },
            ]
        })
        .collect::<Vec<_>>();
    format::table(&["PLUGIN", "STATUS", "MODE", "REVISION", "ACTIONS"], &rows)
}

fn execute(
    ctx: &CommandContext,
    args: &Args,
    connection: Connection,
    view: Option<View>,
) -> Result<CommandOutput, CliError> {
    let body = ctx.client.execute_resolved(&ctx.request, connection)?;
    Ok(format::render(view, &body, args.json())?.into_bytes())
}

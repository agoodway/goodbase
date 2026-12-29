//! Help text. The built-in commands' is in `help/`; a resource's comes from
//! its table entry, so a new command needs no change here.

use crate::{APP, commands, config::AppConfig};

/// The built-in commands, as they are listed in the overview.
const SETUP: &[(&str, &str)] = &[
    ("configure", "Save the server URL and API key"),
    ("login", "Sign in through the browser"),
    ("logout", "Sign out and revoke the stored tokens"),
    ("help", "Show help for a command"),
];
const API: (&str, &str) = ("api", "Send a request to any API endpoint");

/// The help for `command`, or the overview when it is not a command.
pub fn text(command: &str) -> String {
    render(command, APP, &commands::all().collect::<Vec<_>>())
}

pub(crate) fn render(command: &str, config: AppConfig, resources: &[commands::Command]) -> String {
    let text = match command {
        "configure" => include_str!("../help/configure.txt"),
        "login" => include_str!("../help/login.txt"),
        "logout" => include_str!("../help/logout.txt"),
        "api" => include_str!("../help/api.txt"),
        _ => match resources.iter().find(|r| r.name == command) {
            Some(resource) => {
                let mut text = fill(resource.help, config);
                for op in resource.operations {
                    for flag in op.flags {
                        text.push_str(&format!("\n  {} {}  {}\n", op.name, flag.name, flag.help));
                    }
                }
                return text;
            }
            None => return overview(config, resources.iter().copied()),
        },
    };
    fill(text, config)
}

fn fill(text: &str, config: AppConfig) -> String {
    text.replace("{bin}", config.bin_name)
        .replace("{product}", config.product_name)
        .replace("{default_url}", config.default_url)
        .replace("{api_prefix}", config.api_prefix)
        .replace("{config_filename}", config.config_filename)
        .replace("{PREFIX}", config.env_prefix)
}

/// The overview: every command with its summary, in one aligned column
/// however long a resource's name is.
fn overview(config: AppConfig, resources: impl Iterator<Item = commands::Command>) -> String {
    let (installation, accounts): (Vec<_>, Vec<_>) =
        resources.partition(|command| command.runs_installation());
    let summaries = |commands: Vec<commands::Command>| -> Vec<(&str, &str)> {
        commands.iter().map(|c| (c.name, c.summary)).collect()
    };
    let installation = summaries(installation);
    let mut accounts = summaries(accounts);
    accounts.push(API);
    let width = SETUP
        .iter()
        .chain(&installation)
        .chain(&accounts)
        .map(|(name, _)| name.len())
        .max()
        .unwrap_or(0);
    let commands = [
        ("Run the installation:", installation),
        ("Work in an account:", accounts),
    ]
    .iter()
    .filter(|(_, commands)| !commands.is_empty())
    .map(|(title, commands)| format!("{title}\n{}", rows(commands, width)))
    .collect::<Vec<_>>()
    .join("\n\n");
    fill(
        &config
            .root_help
            .replace("{setup}", &rows(SETUP, width))
            .replace("{commands}", &commands),
        config,
    )
}

/// One line per command: its name, padded to `width`, and its summary.
fn rows(items: &[(&str, &str)], width: usize) -> String {
    items
        .iter()
        .map(|(name, summary)| format!("  {name:width$}  {summary}"))
        .collect::<Vec<_>>()
        .join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn product_root_help_and_names() {
        let app = AppConfig {
            root_help: "{product} {bin} {PREFIX} {default_url}",
            product_name: "Widgets",
            bin_name: "widget",
            env_prefix: "W",
            default_url: "https://w.test",
            ..AppConfig::default()
        };
        assert_eq!(
            overview(app, commands::all()),
            "Widgets widget W https://w.test"
        );
    }

    #[test]
    fn superadmin_and_runtime_commands_are_listed_apart() {
        let text = overview(AppConfig::default(), commands::all());
        let lists = |group: &str, name: &str| {
            let mut names = group.lines().filter_map(|l| l.split_whitespace().next());
            names.any(|listed| listed == name)
        };
        let (installation, accounts) = text
            .split_once("Run the installation:\n")
            .and_then(|(_, rest)| rest.split_once("Work in an account:\n"))
            .unwrap();
        for name in ["admin-profiles", "inbound-webhook-endpoints", "runtime"] {
            assert!(lists(installation, name), "{text}");
        }
        for name in [
            "account-inbound-webhook-endpoints",
            "service-accounts",
            "api",
        ] {
            assert!(lists(accounts, name), "{text}");
        }
    }

    #[test]
    fn built_in_and_resource_rows_share_one_width() {
        let text = overview(AppConfig::default(), commands::all());
        let column = |name: &str, summary: &str| {
            let line = text
                .lines()
                .find(|line| line.trim_start().starts_with(name) && line.ends_with(summary))
                .unwrap_or_else(|| panic!("no row for {name}: {text}"));
            line.find(summary).unwrap()
        };
        let expected = column("configure", "Save the server URL and API key");
        assert_eq!(column("help", "Show help for a command"), expected);
        assert_eq!(
            column("api", "Send a request to any API endpoint"),
            expected
        );
        for resource in commands::all() {
            assert_eq!(column(resource.name, resource.summary), expected);
        }
    }
}

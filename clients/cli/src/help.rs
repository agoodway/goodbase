//! Help text. The built-in commands' is in `help/`; a resource's comes from
//! its table entry, so a new command needs no change here.

use crate::{NAME, commands, config};

/// The built-in commands, as they are listed in the overview.
const SETUP: &[(&str, &str)] = &[
    ("configure", "Save the server URL and API key"),
    ("help", "Show help for a command"),
];
const API: (&str, &str) = ("api", "Send a request to any API endpoint");

/// The help for `command`, or the overview when it is not a command.
pub fn text(command: &str) -> String {
    let text = match command {
        "configure" => include_str!("../help/configure.txt"),
        "api" => include_str!("../help/api.txt"),
        _ => match commands::find(command) {
            Some(resource) => resource.help,
            None => return overview(),
        },
    };
    fill(text)
}

fn fill(text: &str) -> String {
    text.replace("{bin}", NAME)
        .replace("{PREFIX}", &config::prefix())
}

/// The overview: every command with its summary, in one aligned column
/// however long a resource's name is.
fn overview() -> String {
    let mut commands: Vec<(&str, &str)> = commands::all()
        .map(|resource| (resource.name, resource.summary))
        .collect();
    commands.push(API);
    let width = SETUP
        .iter()
        .chain(&commands)
        .map(|(name, _)| name.len())
        .max()
        .unwrap_or(0);
    fill(
        &include_str!("../help/root.txt")
            .replace("{setup}", &rows(SETUP, width))
            .replace("{commands}", &rows(&commands, width)),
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
    fn rows_line_up_whatever_the_longest_name_is() {
        let rows = rows(
            &[("api", "One"), ("organizations", "Two")],
            "organizations".len(),
        );
        assert_eq!(rows, "  api            One\n  organizations  Two");
    }

    #[test]
    fn built_in_and_resource_rows_share_one_width() {
        let text = text("");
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

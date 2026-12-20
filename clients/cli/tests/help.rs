mod common;
use common::{cli, fill};
use goodbase_cli::{APP, commands, config::AppConfig};
use tempfile::TempDir;

fn stdout(args: &[&str]) -> String {
    let out = cli(&TempDir::new().unwrap(), args, &[], "");
    assert!(out.status.success(), "{args:?}");
    assert!(out.stderr.is_empty(), "{args:?}");
    String::from_utf8_lossy(&out.stdout).into_owned()
}

/// Whether a line of `text` is `name`, then spaces, then `summary`.
fn lists(text: &str, name: &str, summary: &str) -> bool {
    text.lines().any(|line| {
        line.strip_prefix("  ")
            .and_then(|line| line.strip_prefix(name))
            .is_some_and(|rest| rest.starts_with("  ") && rest.trim_start() == summary)
    })
}

#[test]
fn root_help_lists_built_ins_and_every_resource() {
    let text = stdout(&["help"]);
    if APP.root_help != AppConfig::default().root_help {
        assert_eq!(text, goodbase_cli::help::text(""));
        return;
    }
    assert!(
        lists(&text, "configure", "Save the server URL and API key"),
        "{text}"
    );
    assert!(
        lists(&text, "login", "Sign in through the browser"),
        "{text}"
    );
    assert!(
        lists(&text, "logout", "Sign out and revoke the stored tokens"),
        "{text}"
    );
    assert!(lists(&text, "help", "Show help for a command"), "{text}");
    assert!(
        lists(&text, "api", "Send a request to any API endpoint"),
        "{text}"
    );
    for resource in commands::all() {
        assert!(lists(&text, resource.name, resource.summary), "{text}");
    }
    assert!(text.contains(&fill("{PREFIX}_URL")) && text.contains(&fill("{PREFIX}_API_KEY")));
    assert!(text.ends_with('\n') && !text.ends_with("\n\n"));
}

#[test]
fn every_help_form_prints_the_same_text() {
    for command in ["configure", "login", "logout", "api"]
        .into_iter()
        .chain(commands::all().map(|r| r.name))
    {
        let text = stdout(&["help", command]);
        assert!(!text.is_empty());
        assert_eq!(stdout(&[command, "--help"]), text);
        assert_eq!(stdout(&[command, "-h"]), text);
        assert_eq!(stdout(&[command, "get", "--help"]), text);
    }
    assert_eq!(stdout(&["--help"]), stdout(&["help"]));
    assert_eq!(stdout(&["-h"]), stdout(&["help"]));
}

#[test]
fn no_placeholder_survives() {
    for command in ["", "configure", "login", "logout", "api"]
        .into_iter()
        .chain(commands::all().map(|r| r.name))
    {
        let text = stdout(&["help", command]);
        for token in [
            "{bin}",
            "{commands}",
            "{setup}",
            "{PREFIX}",
            "{product}",
            "{default_url}",
            "{api_prefix}",
            "{config_filename}",
        ] {
            assert!(!text.contains(token), "{command}: {text}");
        }
    }
}

#[test]
fn help_for_an_unknown_command_is_root_help() {
    assert_eq!(stdout(&["help", "nope"]), stdout(&["help"]));
}

#[test]
fn mistakes_point_at_help() {
    let h = TempDir::new().unwrap();
    let out = cli(&h, &[], &[], "");
    assert_eq!(out.status.code(), Some(1));
    assert!(out.stdout.is_empty());
    assert_eq!(
        String::from_utf8_lossy(&out.stderr),
        format!("{}\n", stdout(&["help"]).trim_end())
    );
    let out = cli(&h, &["nope"], &[], "");
    assert_eq!(out.status.code(), Some(1));
    assert_eq!(
        String::from_utf8_lossy(&out.stderr),
        format!(
            "Error: Unknown command: nope\n\n{}\n",
            stdout(&["help"]).trim_end()
        )
    );
}

#[test]
fn help_never_needs_configuration_or_a_server() {
    // --help after a command wins over everything else on the line.
    let text = stdout(&["api", "--typo", "--help"]);
    assert!(text.starts_with(&fill("{bin} api ")));
    // ...wherever it is on the line.
    assert_eq!(stdout(&["api", "--help", "--json"]), text);
    assert_eq!(stdout(&["api", "-h", "get"]), text);
}

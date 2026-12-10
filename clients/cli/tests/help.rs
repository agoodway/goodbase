mod common;
use common::{NAME, cli, fill};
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
    assert!(
        lists(&text, "configure", "Save the server URL and API key"),
        "{text}"
    );
    assert!(lists(&text, "help", "Show help for a command"), "{text}");
    assert!(
        lists(&text, "api", "Send a request to any API endpoint"),
        "{text}"
    );
    assert!(lists(&text, "me", "Who the API key acts as"), "{text}");
    assert!(
        lists(&text, "openapi", "Print the API's OpenAPI document"),
        "{text}"
    );
    assert!(
        lists(
            &text,
            "account-inbound-webhook-handlers",
            "Account-eligible inbound webhook handlers"
        ),
        "{text}"
    );
    assert!(
        lists(
            &text,
            "account-inbound-webhook-endpoints",
            "The account's inbound webhook endpoints"
        ),
        "{text}"
    );
    assert!(
        lists(
            &text,
            "account-inbound-webhook-events",
            "The account's received inbound webhook events and replay"
        ),
        "{text}"
    );
    assert!(text.contains(&fill("{PREFIX}_URL")) && text.contains(&fill("{PREFIX}_API_KEY")));
    assert!(text.ends_with('\n') && !text.ends_with("\n\n"));
}

#[test]
fn every_help_form_prints_the_same_text() {
    for command in ["configure", "api", "me", "openapi"] {
        let text = stdout(&["help", command]);
        assert!(text.starts_with(&format!("{NAME} {command} ")), "{text}");
        assert_eq!(stdout(&[command, "--help"]), text);
        assert_eq!(stdout(&[command, "-h"]), text);
        assert_eq!(stdout(&[command, "get", "--help"]), text);
    }
    assert_eq!(stdout(&["--help"]), stdout(&["help"]));
    assert_eq!(stdout(&["-h"]), stdout(&["help"]));
}

#[test]
fn no_placeholder_survives() {
    for command in [
        "",
        "configure",
        "api",
        "me",
        "openapi",
        "account-inbound-webhook-handlers",
        "account-inbound-webhook-endpoints",
        "account-inbound-webhook-events",
    ] {
        let text = stdout(&["help", command]);
        assert!(
            !text.contains("{bin}") && !text.contains("{commands}") && !text.contains("{setup}")
        );
        assert!(!text.contains("{PREFIX}") && !text.contains("{prefix}"));
        if !matches!(
            command,
            "api"
                | "account-inbound-webhook-endpoints"
                | "account-inbound-webhook-events"
                | "account-inbound-webhook-handlers"
        ) {
            assert!(!text.contains('{'), "{command}: {text}");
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
    assert_eq!(String::from_utf8_lossy(&out.stderr), stdout(&["help"]));
    let out = cli(&h, &["nope"], &[], "");
    assert_eq!(out.status.code(), Some(1));
    assert_eq!(
        String::from_utf8_lossy(&out.stderr),
        format!("Error: Unknown command: nope\n\n{}", stdout(&["help"]))
    );
}

#[test]
fn help_never_needs_configuration_or_a_server() {
    // --help after a command wins over everything else on the line.
    let text = stdout(&["me", "--typo", "--help"]);
    assert!(text.starts_with(&fill("{bin} me ")));
    // ...wherever it is on the line.
    assert_eq!(stdout(&["me", "--help", "--json"]), text);
    assert_eq!(stdout(&["me", "-h", "get"]), text);
}

//! Your product's commands. This file is yours: upstream ships it without
//! commands and never edits it, so a rebase on upstream does not conflict
//! with what you add here.
//!
//! To add a command for a new API route:
//!
//! 1. Run `just spec` to refresh `openapi.json`. `cargo test` now fails,
//!    naming the operation that has no command.
//! 2. Add a `Resource` to `RESOURCES` below, and its help text in
//!    `help/<name>.txt`.
//!
//! The `example` module at the bottom is a worked example for a `widgets`
//! resource. It is compiled and tested, so it stays correct: copy from it.
//!
//! An operation with no view prints the response as indented JSON, and
//! `--json` always prints it unchanged.

// Everything a command needs. Unused until you add one.
#[allow(unused_imports)]
use super::{
    Method::{Delete, Get, Patch, Post, Put},
    Resource, op,
};

pub const RESOURCES: &[Resource] = &[];

/// A worked example: commands for `GET /api/v1/widgets`,
/// `GET /api/v1/widgets/{id}` and `POST /api/v1/widgets`.
///
/// ```text
/// widgets list --query 'limit=5'
/// widgets get <id>
/// widgets create --body '{"name":"x"}'
/// ```
#[cfg(test)]
mod example {
    use super::*;
    use crate::{
        args::{Args, strings},
        request::build,
    };

    const WIDGETS: Resource = Resource {
        name: "widgets",
        summary: "Manage widgets",
        default: "list",
        // In your own resource: include_str!("../../help/widgets.txt")
        help: "{bin} widgets — Manage widgets.\n",
        operations: &[
            op("list", Get, "/widgets").query(),
            op("get", Get, "/widgets/{id}").view(widget),
            op("create", Post, "/widgets").body(),
        ],
    };

    /// What `widgets get <id>` prints without `--json`.
    fn widget(response: &serde_json::Value) -> String {
        let name = response["data"]["name"].as_str().unwrap_or("-");
        format!("Name: {name}\n")
    }

    #[test]
    fn the_example_builds_the_requests_it_describes() {
        let run = |argv: &[&str]| {
            let argv = strings(argv);
            let args = Args::parse(&argv);
            let name = args.positional(0).unwrap_or(WIDGETS.default);
            let operation = WIDGETS.operation(name).unwrap();
            args.validate(
                "widgets",
                |flag| operation.accepts(flag),
                1 + operation.id_count(),
            )
            .unwrap();
            build(operation, &args).unwrap()
        };
        assert_eq!(
            run(&["list", "--query", "limit=5"]).path,
            "/api/v1/widgets?limit=5"
        );
        assert_eq!(run(&[]).path, "/api/v1/widgets");
        assert_eq!(run(&["get", "w1"]).path, "/api/v1/widgets/w1");
        let create = run(&["create", "--body", r#"{"name":"x"}"#]);
        assert_eq!(create.method, Post);
        assert_eq!(create.body.as_deref(), Some(br#"{"name":"x"}"#.as_slice()));
        let view = WIDGETS.operation("get").unwrap().view.unwrap();
        assert_eq!(
            view(&serde_json::json!({"data": {"name": "x"}})),
            "Name: x\n"
        );
    }
}

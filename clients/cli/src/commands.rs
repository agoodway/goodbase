//! Every API resource and operation the CLI has a command for. Option
//! validation, request building, output and help all read from these tables.
//!
//! There are four tables. `base` holds the commands that come with the
//! starter, `webhooks` those of the optional webhooks app, and `agent` those
//! of the optional agent app. `app` is yours: add the commands you run your
//! product with there. Commands for your customers belong in your own copy of
//! the `goodbase-cli` template.
//!
//! To wrap a new endpoint, add an operation (or a resource) to
//! `commands/app.rs`, describe it in `help/<resource>.txt`, and refresh
//! `app_openapi.json` with `just spec-app`. A test fails while the snapshot has
//! a superadmin operation the product table does not cover.

use crate::{APP, client::Client, config::AppConfig, request::Request, service_client};
pub use crate::{
    args::{Args, FlagKind, FlagSpec},
    format::{format_bytes, kv, list, table, text, yes_no},
    output::Error as CliError,
};

pub struct CommandContext {
    pub operation: &'static Operation,
    pub request: Request,
    pub client: Client,
}

impl CommandContext {
    /// Builds a typed [`goodbase_client::Client`] sharing this CLI invocation's
    /// transport, timeout, custom headers, and resolved credentials.
    pub fn sdk_client(&self, args: &Args) -> Result<goodbase_client::Client, CliError> {
        self.client.sdk_client(args)
    }

    /// Builds a typed [`goodbase_client::AccountClient`] for the configured
    /// `--account` (or stored account) sharing this CLI invocation's transport.
    pub fn account_client(&self, args: &Args) -> Result<goodbase_client::AccountClient, CliError> {
        self.client.account_client(args)
    }
}

pub type CommandOutput = Vec<u8>;
pub type CommandHandler = fn(&CommandContext, &Args) -> Result<CommandOutput, CliError>;

pub mod agent;
pub mod app;
pub mod base;
pub mod webhooks;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Method {
    Get,
    Post,
    Put,
    Patch,
    Delete,
}
impl Method {
    pub const ALL: [Self; 5] = [Self::Get, Self::Post, Self::Put, Self::Patch, Self::Delete];
    pub fn as_str(self) -> &'static str {
        goodbase_client::HttpMethod::from(self).as_str()
    }
}

impl From<Method> for goodbase_client::HttpMethod {
    fn from(method: Method) -> Self {
        match method {
            Method::Get => Self::Get,
            Method::Post => Self::Post,
            Method::Put => Self::Put,
            Method::Patch => Self::Patch,
            Method::Delete => Self::Delete,
        }
    }
}

impl From<goodbase_client::HttpMethod> for Method {
    fn from(method: goodbase_client::HttpMethod) -> Self {
        match method {
            goodbase_client::HttpMethod::Get => Self::Get,
            goodbase_client::HttpMethod::Post => Self::Post,
            goodbase_client::HttpMethod::Put => Self::Put,
            goodbase_client::HttpMethod::Patch => Self::Patch,
            goodbase_client::HttpMethod::Delete => Self::Delete,
        }
    }
}

/// Whether an operation takes `--body`.
// No starter command uses this yet; yours will. `allow` rather than
// `expect`, so the lint stays quiet once one does.
#[allow(dead_code)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Body {
    None,
    Optional,
    Required,
}

/// Turns a successful JSON response into the text shown without `--json`.
pub type View = fn(&serde_json::Value) -> String;

/// A command: `<NAME> <resource> [operation] [ids...]`.
pub struct Resource {
    pub name: &'static str,
    /// One line, shown in the list of commands.
    pub summary: &'static str,
    /// The operation run when no subcommand is given.
    pub default: &'static str,
    /// The command's help text; `{bin}` stands for the CLI's name.
    pub help: &'static str,
    pub operations: &'static [Operation],
}
impl Resource {
    pub fn operation(&self, name: &str) -> Option<&'static Operation> {
        self.operations.iter().find(|op| op.name == name)
    }
}

pub struct Operation {
    pub handler: Option<CommandHandler>,
    pub flags: &'static [FlagSpec],
    /// How many positional arguments a handler takes after the path's own.
    pub arguments: usize,
    /// The API routes the handler chooses from. `path` is then only their
    /// common start. Empty for a command that calls `method` and `path`.
    pub routes: &'static [(Method, &'static str)],
    pub api_prefix: Option<&'static str>,
    pub name: &'static str,
    pub method: Method,
    /// Relative to `/api/v1`. Each `{parameter}` takes a positional
    /// argument, in order: `/widgets/{id}`.
    pub path: &'static str,
    /// Whether `--query` (a raw query string) is accepted.
    pub query: bool,
    /// Whether `--body` (a raw JSON request body) is accepted or required.
    pub body: Body,
    pub requires_api_key: bool,
    /// Whether the operation is installation-wide (`superadmin: true`) and must
    /// not accept `--account`.
    pub superadmin: bool,
    /// Whether the operation is user-scoped (`user_scoped: true`) and must
    /// not accept `--account`.
    pub user_scoped: bool,
    /// How to show the response. Without one it is printed as indented JSON.
    pub view: Option<View>,
}

/// An operation with no query, no body and no view, that needs an API key.
/// Chain the methods below to change that.
pub const fn op(name: &'static str, method: Method, path: &'static str) -> Operation {
    Operation {
        name,
        method,
        path,
        query: false,
        body: Body::None,
        requires_api_key: true,
        superadmin: false,
        user_scoped: false,
        view: None,
        handler: None,
        flags: &[],
        arguments: 0,
        routes: &[],
        api_prefix: None,
    }
}
impl Operation {
    pub const fn handler(mut self, handler: CommandHandler) -> Self {
        self.handler = Some(handler);
        self
    }
    pub const fn flags(mut self, flags: &'static [FlagSpec]) -> Self {
        self.flags = flags;
        self
    }
    /// Accept up to `count` positional arguments that are not in the path. The
    /// handler reads them, and reports any it needs that is missing.
    pub const fn arguments(mut self, count: usize) -> Self {
        self.arguments = count;
        self
    }
    /// Name the routes a handler calls instead of `path`.
    pub const fn routes(mut self, routes: &'static [(Method, &'static str)]) -> Self {
        self.routes = routes;
        self
    }
    pub const fn api_prefix(mut self, prefix: &'static str) -> Self {
        self.api_prefix = Some(prefix);
        self
    }
    /// Accept `--query`.
    pub const fn query(mut self) -> Self {
        self.query = true;
        self
    }
    /// Require `--body`.
    pub const fn body(mut self) -> Self {
        self.body = Body::Required;
        self
    }
    /// Accept `--body`, and send no body without it.
    // No starter command uses this yet; yours will. `allow` rather than
    // `expect`, so the lint stays quiet once one does.
    #[allow(dead_code)]
    pub const fn optional_body(mut self) -> Self {
        self.body = Body::Optional;
        self
    }
    /// Send no API key: for an endpoint outside the authenticated pipelines.
    pub const fn public(mut self) -> Self {
        self.requires_api_key = false;
        self
    }
    /// Mark an installation-wide superadmin operation, which rejects `--account`.
    pub const fn superadmin(mut self) -> Self {
        self.superadmin = true;
        self
    }
    /// Mark a user-scoped operation, which rejects `--account`.
    pub const fn user_scoped(mut self) -> Self {
        self.user_scoped = true;
        self
    }
    /// Show the response with `view` instead of as indented JSON.
    pub const fn view(mut self, view: View) -> Self {
        self.view = Some(view);
        self
    }
    /// The names of the path's `{parameters}`, in order.
    pub fn parameters(&self) -> impl Iterator<Item = &'static str> {
        self.path
            .split('/')
            .filter_map(|segment| segment.strip_prefix('{')?.strip_suffix('}'))
    }
    pub fn id_count(&self) -> usize {
        self.parameters().count()
    }
    pub fn accepts(&self, flag: &str) -> bool {
        match flag {
            "--json" => true,
            "--query" => self.query,
            "--body" => self.body != Body::None,
            "--account" => self.requires_api_key && !self.superadmin && !self.user_scoped,
            _ if service_client::FLAGS.contains(&flag) => self.requires_api_key,
            _ => self.flags.iter().any(|spec| spec.name == flag),
        }
    }
}

/// Dispatch kind is assigned by the registry, never inferred from a product name.
#[derive(Clone, Copy)]
pub enum Command {
    Http(&'static Resource),
    LocalRuntime,
}

impl From<&'static Resource> for Command {
    fn from(resource: &'static Resource) -> Self {
        Self::Http(resource)
    }
}

impl Command {
    /// Whether the command is for operating the installation, not for work
    /// inside one account.
    pub fn runs_installation(&self) -> bool {
        matches!(self, Self::LocalRuntime) || self.operations.iter().any(|op| op.superadmin)
    }
}

impl std::ops::Deref for Command {
    type Target = Resource;

    fn deref(&self) -> &'static Resource {
        match self {
            Self::Http(resource) => resource,
            Self::LocalRuntime => &base::RUNTIME,
        }
    }
}

pub fn all() -> impl Iterator<Item = Command> {
    registry(APP, app::RESOURCES)
}

pub fn registry(config: AppConfig, custom: &'static [Resource]) -> impl Iterator<Item = Command> {
    base::RESOURCES
        .iter()
        .chain(
            webhooks::RESOURCES
                .iter()
                .filter(move |_| config.enable_webhooks),
        )
        .chain(
            agent::RESOURCES
                .iter()
                .filter(move |_| config.enable_agents),
        )
        .map(Command::Http)
        .chain([Command::LocalRuntime])
        .filter(move |r| {
            !config.hidden_resources.contains(&r.name) && !custom.iter().any(|c| c.name == r.name)
        })
        .chain(custom.iter().map(Command::Http))
}

pub fn find(name: &str) -> Option<Command> {
    all().find(|resource| resource.name == name)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn registry_hides_disables_and_replaces_by_name() {
        const CUSTOM: &[Resource] = &[Resource {
            name: "me",
            summary: "My replacement",
            default: "show",
            help: "",
            operations: &[op("show", Method::Get, "/profile")],
        }];
        let config = AppConfig {
            hidden_resources: &["accounts"],
            enable_webhooks: false,
            enable_agents: false,
            ..AppConfig::default()
        };
        let resources: Vec<_> = registry(config, CUSTOM).collect();
        assert!(resources.iter().all(|r| r.name != "accounts"
            && !webhooks::RESOURCES.iter().any(|w| w.name == r.name)
            && !agent::RESOURCES.iter().any(|a| a.name == r.name)));
        assert_eq!(resources.iter().filter(|r| r.name == "me").count(), 1);
        assert_eq!(resources.last().unwrap().summary, "My replacement");
    }

    #[test]
    fn runtime_follows_product_selection_and_help() {
        let renamed = AppConfig {
            bin_name: "widget",
            ..AppConfig::default()
        };
        let resources: Vec<_> = registry(renamed, &[]).collect();
        assert!(matches!(
            resources.iter().find(|r| r.name == "runtime"),
            Some(Command::LocalRuntime)
        ));
        assert!(crate::help::render("runtime", renamed, &resources).starts_with("widget runtime"));

        let hidden = AppConfig {
            hidden_resources: &["runtime"],
            ..renamed
        };
        let resources: Vec<_> = registry(hidden, &[]).collect();
        assert!(!resources.iter().any(|r| r.name == "runtime"));
        assert_eq!(
            crate::help::render("runtime", hidden, &resources),
            crate::help::render("", hidden, &resources)
        );
        assert!(crate::run(&["runtime".into()], &resources, hidden.api_prefix).is_err());

        const CUSTOM: &[Resource] = &[Resource {
            name: "runtime",
            summary: "Product runtime",
            default: "show",
            help: "{bin} product command",
            operations: &[op("show", Method::Get, "/product")],
        }];
        let resources: Vec<_> = registry(renamed, CUSTOM).collect();
        let selected: Vec<_> = resources.iter().filter(|r| r.name == "runtime").collect();
        assert!(matches!(selected.as_slice(), [Command::Http(_)]));
        assert_eq!(
            crate::help::render("runtime", renamed, &resources),
            "widget product command"
        );
        let argv = ["runtime".into(), "discover".into()];
        assert!(
            matches!(crate::run(&argv, &resources, renamed.api_prefix), Err(CliError::Message(msg)) if msg.contains("Unknown runtime subcommand"))
        );
    }

    #[test]
    fn flag_names_have_consistent_kinds_across_subcommands() {
        for resource in all() {
            let mut kinds = std::collections::HashMap::new();
            for flag in resource.operations.iter().flat_map(|op| op.flags) {
                assert!(
                    flag.name.starts_with("--")
                        && !matches!(
                            flag.name,
                            "--json"
                                | "--help"
                                | "--config"
                                | "--env"
                                | "--account"
                                | "--timeout"
                                | "--header"
                                | "--query"
                                | "--body"
                        )
                        && !service_client::FLAGS.contains(&flag.name),
                    "{}: invalid flag {}",
                    resource.name,
                    flag.name
                );
                assert!(
                    kinds
                        .insert(flag.name, flag.kind)
                        .is_none_or(|kind| kind == flag.kind),
                    "{}: inconsistent flag kind for {}",
                    resource.name,
                    flag.name
                );
            }
        }
    }

    #[test]
    fn every_operation_in_the_snapshot_has_a_command() {
        coverage(goodbase_client::generated::UPSTREAM_OPENAPI_JSON, false);
    }

    #[test]
    fn every_operation_in_first_party_plugin_contracts_has_a_command() {
        for contract in [
            include_str!("../contracts/crm.openapi.json"),
            include_str!("../contracts/agent.openapi.json"),
            include_str!("../contracts/integrations.openapi.json"),
        ] {
            coverage(contract, false);
        }
    }

    #[test]
    fn sdk_path_scoping_matches_cli_base_commands() {
        for sdk_op in goodbase_client::generated::OPERATIONS {
            let cli_op = base::RESOURCES
                .iter()
                .flat_map(|r| r.operations)
                .find(|op| {
                    let prefix = op.api_prefix.unwrap_or("/api/v1");
                    goodbase_client::HttpMethod::from(op.method) == sdk_op.method
                        && format!("{prefix}{}", op.path) == sdk_op.path
                })
                .unwrap_or_else(|| {
                    panic!(
                        "SDK operation {} {} missing from CLI base commands",
                        sdk_op.method.as_str(),
                        sdk_op.path
                    )
                });
            assert_eq!(
                cli_op.user_scoped,
                sdk_op.user_scoped,
                "user_scoped mismatch for {} {}",
                sdk_op.method.as_str(),
                sdk_op.path
            );
            assert_eq!(
                goodbase_client::is_user_scoped_path(sdk_op.path),
                cli_op.user_scoped,
                "goodbase_client::is_user_scoped_path mismatch for {}",
                sdk_op.path
            );
        }
    }

    #[test]
    fn superadmin_operations_in_the_app_snapshot_have_commands() {
        coverage(include_str!("commands/app_openapi.json"), true);
    }

    fn coverage(snapshot: &str, product: bool) {
        let spec: serde_json::Value = serde_json::from_str(snapshot).unwrap();
        for (path, item) in spec["paths"].as_object().unwrap() {
            for (method, spec_op) in item.as_object().unwrap() {
                if !Method::ALL
                    .iter()
                    .any(|m| m.as_str().eq_ignore_ascii_case(method))
                {
                    continue; // `parameters`, `summary` and the like
                }
                let matches_op = |o: &&Operation| {
                    let prefix =
                        o.api_prefix
                            .unwrap_or(if product { APP.api_prefix } else { "/api/v1" });
                    let calls = |m: Method, p: &str| {
                        m.as_str().eq_ignore_ascii_case(method) && format!("{prefix}{p}") == *path
                    };
                    if o.routes.is_empty() {
                        calls(o.method, o.path)
                    } else {
                        o.routes.iter().any(|(m, p)| calls(*m, p))
                    }
                };
                let matched = if product {
                    app::RESOURCES
                        .iter()
                        .flat_map(|r| r.operations)
                        .find(matches_op)
                } else {
                    let original = base::RESOURCES
                        .iter()
                        .chain(webhooks::RESOURCES)
                        .chain(agent::RESOURCES)
                        .chain([&base::RUNTIME]);
                    let active = registry(APP, app::RESOURCES)
                        .filter(|r| !app::RESOURCES.iter().any(|c| c.name == r.name));
                    let op = active.flat_map(|r| r.operations).find(matches_op);
                    if op.is_none() && original.flat_map(|r| r.operations).any(|o| matches_op(&o)) {
                        continue; // Deliberately hidden, disabled or shadowed.
                    }
                    op
                };
                let spec_superadmin = spec_op["x-access"]["superadmin"].as_bool().unwrap_or(false);
                let Some(op) = matched else {
                    if product && !spec_superadmin {
                        continue; // For customers, so it may have no admin command.
                    }
                    let target = if product { "app" } else { "base" };
                    panic!("no command for {method} {path}: add one in src/commands/{target}.rs");
                };
                assert_eq!(
                    op.superadmin, spec_superadmin,
                    "{method} {path}: command .superadmin() must match x-access.superadmin in openapi.json"
                );
                let spec_user_scoped = spec_op["x-access"]["user_scoped"]
                    .as_bool()
                    .unwrap_or(false);
                assert_eq!(
                    op.user_scoped, spec_user_scoped,
                    "{method} {path}: command .user_scoped() must match x-access.user_scoped in openapi.json"
                );
            }
        }
    }

    #[test]
    fn resource_names_are_unique_and_not_built_in_commands() {
        let mut seen = Vec::new();
        for resource in all() {
            assert!(!seen.contains(&resource.name), "{} twice", resource.name);
            assert!(
                !matches!(
                    resource.name,
                    "configure" | "login" | "logout" | "api" | "help"
                ),
                "{} is a built-in command",
                resource.name
            );
            seen.push(resource.name);
        }
    }

    #[test]
    fn defaults_match_the_dispatch_kind() {
        for resource in all() {
            if let Command::LocalRuntime = resource {
                assert_eq!(resource.operations.len(), 5);
                for operation in resource.operations {
                    assert_eq!(operation.method.as_str(), "GET");
                    assert!(operation.requires_api_key);
                    assert!(!operation.superadmin && !operation.user_scoped);
                }
                assert_eq!(resource.default, "discover");
                continue;
            }
            assert!(
                resource.operation(resource.default).is_some(),
                "{}: no operation named {}",
                resource.name,
                resource.default
            );
        }
    }

    #[test]
    fn operations_accept_only_the_options_they_declare() {
        let plain = op("get", Method::Get, "/widgets/{id}/parts/{part_id}");
        assert_eq!(plain.id_count(), 2);
        assert!(plain.accepts("--json"));
        assert!(plain.accepts("--account"));
        assert!(!plain.accepts("--query") && !plain.accepts("--body"));
        let full = op("create", Method::Post, "/widgets")
            .query()
            .optional_body();
        assert!(full.accepts("--query") && full.accepts("--body") && full.accepts("--account"));
        assert!(!full.accepts("--typo"));
        let public_op = op("get", Method::Get, "/openapi").public();
        assert!(!public_op.accepts("--account"));
        assert!(plain.accepts("--client-id") && !public_op.accepts("--client-id"));
        let admin_op = op("list", Method::Get, "/admin/check").superadmin();
        assert!(!admin_op.accepts("--account"));
        let user_op = op("list", Method::Get, "/accounts").user_scoped();
        assert!(!user_op.accepts("--account"));
    }
}

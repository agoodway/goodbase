//! Every API resource and operation the CLI has a command for. Option
//! validation, request building, output and help all read from these tables.
//!
//! There are two tables. `base` holds the commands that come with the
//! starter. `app` is yours: add your product's commands there.
//!
//! To wrap a new endpoint, add an operation (or a resource) to
//! `commands/app.rs`, describe it in `help/<resource>.txt`, and refresh
//! `openapi.json` with `just spec`. A test fails while the snapshot has an
//! operation neither table covers.

pub mod app;
pub mod base;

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
        match self {
            Self::Get => "GET",
            Self::Post => "POST",
            Self::Put => "PUT",
            Self::Patch => "PATCH",
            Self::Delete => "DELETE",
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
        view: None,
    }
}
impl Operation {
    /// Accept `--query`.
    // No starter command uses this yet; yours will. `allow` rather than
    // `expect`, so the lint stays quiet once one does.
    #[allow(dead_code)]
    pub const fn query(mut self) -> Self {
        self.query = true;
        self
    }
    /// Require `--body`.
    // No starter command uses this yet; yours will. `allow` rather than
    // `expect`, so the lint stays quiet once one does.
    #[allow(dead_code)]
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
            _ => false,
        }
    }
}

/// Every resource: the starter's, then yours.
pub fn all() -> impl Iterator<Item = &'static Resource> {
    base::RESOURCES.iter().chain(app::RESOURCES)
}
pub fn find(name: &str) -> Option<&'static Resource> {
    all().find(|resource| resource.name == name)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_operation_in_the_snapshot_has_a_command() {
        let spec: serde_json::Value =
            serde_json::from_str(include_str!("../openapi.json")).unwrap();
        for (path, item) in spec["paths"].as_object().unwrap() {
            for method in item.as_object().unwrap().keys() {
                if !Method::ALL
                    .iter()
                    .any(|m| m.as_str().eq_ignore_ascii_case(method))
                {
                    continue; // `parameters`, `summary` and the like
                }
                let covered = all().flat_map(|r| r.operations).any(|o| {
                    o.method.as_str().eq_ignore_ascii_case(method)
                        && format!("{}{}", crate::request::PREFIX, o.path) == *path
                });
                assert!(
                    covered,
                    "no command for {method} {path}: add one in src/commands/app.rs"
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
                !matches!(resource.name, "configure" | "api" | "help"),
                "{} is a built-in command",
                resource.name
            );
            seen.push(resource.name);
        }
    }

    #[test]
    fn every_resource_default_names_one_of_its_operations() {
        for resource in all() {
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
        assert!(!plain.accepts("--query") && !plain.accepts("--body"));
        let full = op("create", Method::Post, "/widgets")
            .query()
            .optional_body();
        assert!(full.accepts("--query") && full.accepts("--body"));
        assert!(!full.accepts("--typo"));
    }
}

use crate::{
    NAME,
    commands::{Operation, Resource},
    output::Error,
};

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum FlagKind {
    Switch,
    Value,
}

pub struct FlagSpec {
    /// Include the leading dashes, e.g. `--tag`.
    pub name: &'static str,
    pub kind: FlagKind,
    pub required: bool,
    pub repeatable: bool,
    pub help: &'static str,
}

/// Options take a value unless declared as switches. Built-in options use
/// the last supplied value. A bare `--` ends option parsing.
pub struct Args<'a> {
    flags: &'static [FlagSpec],
    positionals: Vec<&'a str>,
    options: Vec<(&'a str, Option<&'a str>)>,
    switches: Vec<&'a str>,
}
impl<'a> Args<'a> {
    pub fn parse(argv: &'a [String]) -> Self {
        Self::parse_with(argv, |_| false)
    }
    pub(crate) fn with_flags(argv: &'a [String], flags: &'static [FlagSpec]) -> Self {
        let mut args = Self::parse_with(argv, |arg| {
            flags
                .iter()
                .any(|f| f.name == arg && f.kind == FlagKind::Switch)
        });
        args.flags = flags;
        args
    }
    pub fn for_resource(
        argv: &'a [String],
        resource: &Resource,
    ) -> Result<(&'static Operation, Self), Error> {
        let mut implicit = None;
        let mut invalid = None;
        for operation in resource.operations {
            if let Some(args) = Self::matching_operation(argv, resource, operation) {
                match args.validate(
                    resource.name,
                    |flag| operation.accepts(flag),
                    1 + operation.id_count() + operation.arguments,
                ) {
                    Ok(()) if args.positional(0).is_some() => return Ok((operation, args)),
                    Ok(()) => implicit = Some((operation, args)),
                    Err(error) => invalid = Some(error),
                }
            }
        }
        if let Some(candidate) = implicit {
            return Ok(candidate);
        }
        if let Some(error) = invalid {
            return Err(error);
        }
        let command = resource.name;
        let name = Self::parse(argv).positional(0).unwrap_or(resource.default);
        Err(
            format!("Unknown {command} subcommand: {name}. Run '{NAME} help {command}' for usage.")
                .into(),
        )
    }

    fn matching_operation(
        argv: &'a [String],
        resource: &Resource,
        operation: &Operation,
    ) -> Option<Self> {
        let mut args = Self::parse_with(argv, |arg| {
            operation
                .flags
                .iter()
                .any(|f| f.name == arg && f.kind == FlagKind::Switch)
        });
        // Treat a multi-word operation as one positional so path IDs
        // always start at index 1, even with flags between the words.
        if let Some((group, action)) = operation.name.split_once(' ')
            && args.positionals.starts_with(&[group, action])
        {
            args.positionals.splice(..2, [operation.name]);
        }
        if args.positional(0).unwrap_or(resource.default) == operation.name {
            args.flags = operation.flags;
            Some(args)
        } else {
            None
        }
    }

    fn parse_with(argv: &'a [String], custom_switch: impl Fn(&str) -> bool) -> Self {
        let mut args = Self {
            flags: &[],
            positionals: Vec::new(),
            options: Vec::new(),
            switches: Vec::new(),
        };
        let mut argv = argv.iter().map(String::as_str).peekable();
        while let Some(arg) = argv.next() {
            if arg == "--" {
                args.positionals.extend(argv);
                break;
            }
            if arg == "--json" || custom_switch(arg) {
                args.switches.push(arg);
            } else if !arg.starts_with('-') || arg == "-" {
                args.positionals.push(arg);
            } else if let Some((name, value)) = arg.split_once('=') {
                args.options.push((name, Some(value)));
            } else {
                let value = argv
                    .next_if(|value| !value.starts_with("--") && !matches!(*value, "-h" | "-v"));
                args.options.push((arg, value));
            }
        }
        args
    }
    fn is_switch(&self, name: &str) -> bool {
        name == "--json"
            || self
                .flags
                .iter()
                .any(|f| f.name == name && f.kind == FlagKind::Switch)
    }
    pub fn switch(&self, name: &str) -> bool {
        self.switches.contains(&name)
    }
    pub fn values<'b>(&'b self, name: &'b str) -> impl Iterator<Item = &'a str> + 'b {
        self.options
            .iter()
            .filter(move |(key, _)| *key == name)
            .filter_map(|(_, v)| *v)
    }
    /// Reject typos, missing values, and stray arguments before reading any
    /// configuration or sending a request. `--env` is allowed everywhere.
    pub fn validate(
        &self,
        command: &str,
        allowed: impl Fn(&str) -> bool,
        max_positionals: usize,
    ) -> Result<(), Error> {
        let unknown = |name: &str| {
            format!("Unknown option: {name}. Run '{NAME} help {command}' for options.")
        };
        for switch in &self.switches {
            if !allowed(switch) {
                return Err(unknown(switch).into());
            }
        }
        for (name, value) in &self.options {
            // A switch written as `--json=<value>` is not an option.
            if self.is_switch(name)
                || (!matches!(*name, "--env" | "--config" | "--timeout" | "--header")
                    && !allowed(name))
            {
                return Err(unknown(name).into());
            }
            if value.is_none() || (*name == "--config" && *value == Some("")) {
                return Err(format!("{name} requires a value.").into());
            }
        }
        for spec in self.flags {
            let count = match spec.kind {
                FlagKind::Switch => self.switches.iter().filter(|s| **s == spec.name).count(),
                FlagKind::Value => self.values(spec.name).count(),
            };
            if spec.required && count == 0 {
                return Err(format!("{} is required.", spec.name).into());
            }
            if !spec.repeatable && count > 1 {
                return Err(format!("{} may only be supplied once.", spec.name).into());
            }
        }
        if let Some(extra) = self.positionals.get(max_positionals) {
            return Err(format!(
                "Unexpected argument: {extra}. Run '{NAME} help {command}' for usage."
            )
            .into());
        }
        Ok(())
    }
    pub fn flag(&self, name: &str) -> Option<&'a str> {
        self.options
            .iter()
            .rev()
            .find(|(option, _)| *option == name)
            .and_then(|(_, value)| *value)
    }
    pub fn positional(&self, index: usize) -> Option<&'a str> {
        self.positionals.get(index).copied()
    }
    pub fn json(&self) -> bool {
        self.switches.contains(&"--json")
    }
}

#[cfg(test)]
pub fn strings(args: &[&str]) -> Vec<String> {
    args.iter().map(|&arg| arg.into()).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn values_positionals_and_json_are_separated() {
        let argv = strings(&["get", "--env", "qa", "id", "--json", "--page=-1", "-"]);
        let args = Args::parse(&argv);
        assert_eq!(args.positional(0), Some("get"));
        assert_eq!(args.positional(1), Some("id"));
        assert_eq!(args.positional(2), Some("-"));
        assert_eq!(args.flag("--env"), Some("qa"));
        assert_eq!(args.flag("--page"), Some("-1"));
        assert!(args.json());
    }

    #[test]
    fn everything_after_a_double_dash_is_positional() {
        let argv = strings(&["get", "--json", "--", "-5", "--env", "--json"]);
        let args = Args::parse(&argv);
        assert!(args.json());
        assert_eq!(args.positional(1), Some("-5"));
        assert_eq!(args.positional(2), Some("--env"));
        assert_eq!(args.positional(3), Some("--json"));
        assert_eq!(args.flag("--env"), None);
        assert!(args.validate("x", |flag| flag == "--json", 4).is_ok());
    }

    #[test]
    fn the_last_repeated_option_wins() {
        let argv = strings(&["--status", "new", "--status=archived"]);
        assert_eq!(Args::parse(&argv).flag("--status"), Some("archived"));
    }

    #[test]
    fn validation_reports_unknown_options_before_missing_values() {
        let argv = strings(&["--typo"]);
        let Err(Error::Message(message)) = Args::parse(&argv).validate("x", |_| false, 1) else {
            panic!("expected an error");
        };
        assert!(message.starts_with("Unknown option: --typo"));
        let argv = strings(&["--status", "--json"]);
        let Err(Error::Message(message)) = Args::parse(&argv).validate("x", |_| true, 1) else {
            panic!("expected an error");
        };
        assert_eq!(message, "--status requires a value.");
    }

    #[test]
    fn validation_rejects_extra_positionals() {
        let argv = strings(&["get", "a", "b"]);
        let args = Args::parse(&argv);
        assert!(args.validate("x", |_| true, 2).is_err());
        assert!(args.validate("x", |_| true, 3).is_ok());
    }

    #[test]
    fn env_is_allowed_everywhere_and_json_takes_no_value() {
        let argv = strings(&["--env", "qa"]);
        assert!(Args::parse(&argv).validate("x", |_| false, 0).is_ok());
        let argv = strings(&["--json=yes"]);
        assert!(Args::parse(&argv).validate("x", |_| true, 0).is_err());
        let argv = strings(&["--json"]);
        assert!(Args::parse(&argv).validate("x", |_| false, 0).is_err());
    }
}

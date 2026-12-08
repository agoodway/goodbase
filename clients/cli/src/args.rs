use crate::{NAME, output::Error};

/// The options that take no value. They never consume the next argument.
pub const SWITCHES: &[&str] = &["--json"];

/// Arguments after the command name. Every option except the `SWITCHES`
/// takes a value, written `--flag value` or `--flag=value`; values beginning
/// with `--` must use the `=` form. When an option repeats, the last value
/// wins. Everything after a bare `--` is positional, so an ID that starts
/// with a dash can be passed: `get -- -5`.
pub struct Args<'a> {
    positionals: Vec<&'a str>,
    options: Vec<(&'a str, Option<&'a str>)>,
    switches: Vec<&'a str>,
}
impl<'a> Args<'a> {
    pub fn parse(argv: &'a [String]) -> Self {
        let mut args = Self {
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
            if SWITCHES.contains(&arg) {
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
            if *name != "--env" && (SWITCHES.contains(name) || !allowed(name)) {
                return Err(unknown(name).into());
            }
            if value.is_none() {
                return Err(format!("{name} requires a value.").into());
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

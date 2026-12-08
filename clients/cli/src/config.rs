//! Where the CLI finds the server and its API key.
//!
//! Named environments are stored in `~/.<NAME>.json`. Two environment
//! variables, `<PREFIX>_URL` and `<PREFIX>_API_KEY`, override the stored
//! values, so a CI job can run with no config file at all.

use crate::{NAME, args::Args, output::Error};
use serde::{Deserialize, Serialize};
use std::{
    fs,
    io::{self, BufRead, IsTerminal, Write},
    path::{Path, PathBuf},
};

/// The URL `configure` offers first: the app's default dev server.
pub const DEFAULT_URL: &str = "http://localhost:4000";

#[derive(Default, Deserialize, Serialize)]
pub struct Config {
    pub default_env: Option<String>,
    pub environments: Option<Vec<Environment>>,
}
#[derive(Clone, Deserialize, Serialize)]
pub struct Environment {
    pub name: String,
    pub base_url: Option<String>,
    pub api_key: Option<String>,
}

/// What a request needs: where to send it, and the key to send, if any.
pub struct Connection {
    pub base_url: String,
    pub api_key: Option<String>,
}
/// Shows the key masked, so it cannot leak through a debug print.
impl std::fmt::Debug for Connection {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Connection")
            .field("base_url", &self.base_url)
            .field("api_key", &self.api_key.as_deref().map(mask))
            .finish()
    }
}

fn file() -> String {
    format!(".{NAME}.json")
}
/// The prefix of the environment variables: `goodbase` reads `GOODBASE_URL`.
pub fn prefix() -> String {
    NAME.to_uppercase().replace('-', "_")
}
fn variable(suffix: &str) -> (String, Option<String>) {
    let name = format!("{}_{suffix}", prefix());
    let value = std::env::var(&name).ok();
    (name, value)
}
fn home() -> Result<PathBuf, Error> {
    let value = if cfg!(windows) {
        std::env::var_os("USERPROFILE").or_else(|| std::env::var_os("HOME"))
    } else {
        std::env::var_os("HOME")
    };
    value
        .map(PathBuf::from)
        .ok_or_else(|| "home directory is not set.".into())
}
/// A trimmed value, or `None` when nothing is left.
fn clean(value: Option<&str>) -> Option<&str> {
    value.map(str::trim).filter(|value| !value.is_empty())
}

/// The connection for a request: `env` (the `--env` option) or the default
/// environment, with each environment variable overriding its stored value.
pub fn resolve(env: Option<&str>) -> Result<Connection, Error> {
    let (_, url) = variable("URL");
    let (_, key) = variable("API_KEY");
    // With both variables set and no --env, the file is not needed, so it
    // is not read: there need be no file, nor even a home directory.
    let config = if env.is_none() && clean(url.as_deref()).and(clean(key.as_deref())).is_some() {
        Config::default()
    } else {
        Config::load()?
    };
    resolve_from(&config, env, url.as_deref(), key.as_deref())
}
fn resolve_from(
    config: &Config,
    env: Option<&str>,
    url_var: Option<&str>,
    key_var: Option<&str>,
) -> Result<Connection, Error> {
    // The default environment is only looked up when one of its values is
    // needed: a named one must always exist.
    let overridden = clean(url_var).and(clean(key_var)).is_some();
    let default = config.default_env.as_deref().filter(|_| !overridden);
    let stored = match env.or(default) {
        Some(name) => Some(
            config
                .get(name)
                .ok_or_else(|| format!("no environment '{name}' found."))?,
        ),
        None => None,
    };
    let base_url = clean(url_var)
        .or_else(|| clean(stored.and_then(|env| env.base_url.as_deref())))
        .ok_or_else(|| {
            format!(
                "no base URL configured. Run '{NAME} configure' or set {}_URL.",
                prefix()
            )
        })?
        .trim_end_matches('/')
        .to_owned();
    let api_key = clean(key_var)
        .or_else(|| clean(stored.and_then(|env| env.api_key.as_deref())))
        .map(str::to_owned);
    Ok(Connection { base_url, api_key })
}

impl Config {
    pub fn load() -> Result<Self, Error> {
        Self::load_at(&home()?)
    }
    fn load_at(home: &Path) -> Result<Self, Error> {
        let path = home.join(file());
        match fs::read(&path) {
            Ok(bytes) => serde_json::from_slice(&bytes).map_err(|e| {
                // A wrong type's message quotes the value it found, which
                // could be a key, so only where it is gets reported.
                let problem = if e.is_data() {
                    format!(
                        "unexpected value at line {} column {}",
                        e.line(),
                        e.column()
                    )
                } else {
                    e.to_string()
                };
                format!("could not parse {}: {problem}", path.display()).into()
            }),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(Self::default()),
            Err(e) => Err(format!("could not read {}: {e}", path.display()).into()),
        }
    }
    fn save_at(&self, home: &Path) -> Result<(), Error> {
        let bytes = serde_json::to_vec_pretty(self).map_err(|e| e.to_string())?;
        let path = home.join(file());
        let failed = |e: io::Error| format!("could not save {}: {e}", path.display());
        // A config file that is a symlink (kept in a dotfiles folder, say)
        // stays one: the file it points at is the one replaced.
        let target = match fs::symlink_metadata(&path) {
            Ok(meta) if meta.file_type().is_symlink() => fs::canonicalize(&path).map_err(failed)?,
            _ => path.clone(),
        };
        let dir = target.parent().unwrap_or(home);
        // A same-directory temporary file keeps replacement on one filesystem.
        // NamedTempFile creates private (0600) files and removes them on failure.
        let mut file = tempfile::NamedTempFile::new_in(dir).map_err(failed)?;
        file.write_all(&bytes).map_err(failed)?;
        file.as_file().sync_all().map_err(failed)?;
        file.persist(&target).map_err(|e| failed(e.error))?;
        // Syncing the directory makes the rename durable. The file is
        // already saved, so a failure here is not a failed save.
        #[cfg(unix)]
        let _ = fs::File::open(dir).and_then(|dir| dir.sync_all());
        Ok(())
    }

    fn get(&self, name: &str) -> Option<&Environment> {
        self.environments
            .as_ref()?
            .iter()
            .find(|env| env.name == name)
    }
    fn set(&mut self, name: &str, url: Option<String>, key: Option<String>) {
        let url = url.map(|url| url.trim_end_matches('/').to_owned());
        let envs = self.environments.get_or_insert_default();
        if let Some(env) = envs.iter_mut().find(|e| e.name == name) {
            if url.is_some() {
                env.base_url = url;
            }
            if key.is_some() {
                env.api_key = key;
            }
        } else {
            envs.push(Environment {
                name: name.into(),
                base_url: url,
                api_key: key,
            });
        }
        if self.default_env.is_none() {
            self.default_env = Some(name.into());
        }
    }
}

/// A key with only its first and last four characters showing. A key too
/// short for that to hide most of it is hidden entirely.
fn mask(key: &str) -> String {
    let chars: Vec<char> = key.chars().collect();
    if chars.len() < 16 {
        return "****".into();
    }
    let first: String = chars[..4].iter().collect();
    let last: String = chars[chars.len() - 4..].iter().collect();
    format!("{first}****{last}")
}
/// The first nonempty value in precedence order: flag, prompt, stored, fallback.
fn choose(
    typed: Option<&str>,
    prompted: Option<&str>,
    stored: Option<&str>,
    fallback: Option<&str>,
) -> Option<String> {
    [typed, prompted, stored]
        .into_iter()
        .filter_map(clean)
        .next()
        .or(fallback)
        .map(str::to_owned)
}
/// Read the API key without echoing it when typed at a terminal.
fn read_secret(stdin: &mut impl BufRead) -> Result<String, Error> {
    if io::stdin().is_terminal() {
        return Ok(rpassword::read_password()?);
    }
    let mut line = String::new();
    stdin.read_line(&mut line)?;
    Ok(line)
}
fn show(env: &Environment) -> String {
    format!(
        "Environment: {}\n  URL:     {}\n  API Key: {}\n",
        env.name,
        env.base_url.as_deref().unwrap_or("(not set)"),
        env.api_key
            .as_deref()
            .map_or_else(|| "(not set)".into(), mask)
    )
}
/// The variables that are set, which override every stored environment.
fn overrides() -> String {
    let (url_name, url) = variable("URL");
    let (key_name, key) = variable("API_KEY");
    let mut lines = String::new();
    if let Some(url) = clean(url.as_deref()) {
        lines += &format!("  {url_name}:     {url}\n");
    }
    if let Some(key) = clean(key.as_deref()) {
        lines += &format!("  {key_name}: {}\n", mask(key));
    }
    if lines.is_empty() {
        return lines;
    }
    format!("Overrides:\n{lines}")
}
fn show_all(args: &Args<'_>) -> Result<(), Error> {
    let config = Config::load()?;
    let mut text = String::new();
    if let Some(name) = args.flag("--env") {
        let env = config
            .get(name)
            .ok_or_else(|| format!("no environment '{name}' found."))?;
        text += &show(env);
        text += "\n";
    } else {
        text += &format!(
            "Default: {}\n\n",
            config.default_env.as_deref().unwrap_or("(none)")
        );
        match config.environments.as_deref() {
            None | Some([]) => text += "No environments configured.\n\n",
            Some(envs) => {
                for env in envs {
                    text += &show(env);
                    text += "\n";
                }
            }
        }
    }
    text += &overrides();
    crate::output::write(format!("{}\n", text.trim_end()))
}

/// The `configure` command.
pub fn run(args: &Args<'_>) -> Result<(), Error> {
    let show = match args.positional(0) {
        Some("show") => true,
        None => false,
        Some(other) => {
            return Err(format!(
                "Unknown configure subcommand: {other}. Run '{NAME} help configure' for usage."
            )
            .into());
        }
    };
    args.validate(
        "configure",
        |flag| !show && matches!(flag, "--url" | "--api-key"),
        1,
    )?;
    if show {
        return show_all(args);
    }
    let name = args.flag("--env").unwrap_or("default");
    let mut config = Config::load()?;
    let old = config.get(name);
    let (mut url_input, mut key_input) = (String::new(), String::new());
    if args.flag("--url").is_none() && args.flag("--api-key").is_none() {
        let mut stdin = io::stdin().lock();
        crate::output::write(format!(
            "Base URL [{}]: ",
            old.and_then(|e| e.base_url.as_deref())
                .unwrap_or(DEFAULT_URL)
        ))?;
        stdin.read_line(&mut url_input)?;
        crate::output::write("API Key: ")?;
        key_input = read_secret(&mut stdin)?;
    }
    let url = choose(
        args.flag("--url"),
        Some(&url_input),
        old.and_then(|e| e.base_url.as_deref()),
        Some(DEFAULT_URL),
    );
    let key = choose(
        args.flag("--api-key"),
        Some(&key_input),
        old.and_then(|e| e.api_key.as_deref()),
        None,
    );
    let keyless = key.is_none();
    config.set(name, url, key);
    config.save_at(&home()?)?;
    let mut saved = format!("Configuration saved for environment '{name}'.\n");
    if keyless {
        saved += &format!("No API key is set. Add one with '{NAME} configure --api-key <key>'.\n");
    }
    crate::output::write(saved)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn stored() -> Config {
        Config {
            default_env: Some("dev".into()),
            environments: Some(vec![Environment {
                name: "dev".into(),
                base_url: Some("http://file".into()),
                api_key: Some("sk_file".into()),
            }]),
        }
    }
    fn pair(c: &Connection) -> (&str, Option<&str>) {
        (c.base_url.as_str(), c.api_key.as_deref())
    }
    fn message(result: Result<Connection, Error>) -> String {
        match result {
            Err(Error::Message(message)) => message,
            other => panic!("expected an error message, got {other:?}"),
        }
    }

    #[test]
    fn stored_values_are_used_without_variables() {
        let c = resolve_from(&stored(), None, None, None).unwrap();
        assert_eq!(pair(&c), ("http://file", Some("sk_file")));
    }

    #[test]
    fn each_variable_overrides_its_stored_value_alone() {
        let c = resolve_from(&stored(), None, Some("http://var"), None).unwrap();
        assert_eq!(pair(&c), ("http://var", Some("sk_file")));
        let c = resolve_from(&stored(), None, None, Some("sk_var")).unwrap();
        assert_eq!(pair(&c), ("http://file", Some("sk_var")));
    }

    #[test]
    fn both_variables_need_no_config() {
        let c = resolve_from(&Config::default(), None, Some("http://var"), Some("sk_var")).unwrap();
        assert_eq!(pair(&c), ("http://var", Some("sk_var")));
    }

    #[test]
    fn empty_variables_count_as_unset() {
        let c = resolve_from(&stored(), None, Some(""), Some("")).unwrap();
        assert_eq!(pair(&c), ("http://file", Some("sk_file")));
    }

    #[test]
    fn a_missing_named_environment_is_an_error_even_with_variables() {
        let result = resolve_from(&stored(), Some("nope"), Some("http://var"), Some("sk_var"));
        assert_eq!(message(result), "no environment 'nope' found.");
    }

    #[test]
    fn a_stale_default_environment_is_an_error() {
        let config = Config {
            default_env: Some("gone".into()),
            environments: Some(vec![]),
        };
        let result = resolve_from(&config, None, None, None);
        assert_eq!(message(result), "no environment 'gone' found.");
    }

    #[test]
    fn a_stale_default_environment_does_not_matter_with_both_variables() {
        let config = Config {
            default_env: Some("gone".into()),
            environments: Some(vec![]),
        };
        let c = resolve_from(&config, None, Some("http://var"), Some("sk_var")).unwrap();
        assert_eq!(pair(&c), ("http://var", Some("sk_var")));
        // One variable alone still needs the environment for the other value.
        let result = resolve_from(&config, None, Some("http://var"), None);
        assert_eq!(message(result), "no environment 'gone' found.");
    }

    #[test]
    fn a_connection_never_shows_its_key_when_debug_printed() {
        let c = resolve_from(&stored(), None, None, Some("sk_1234567890abcdef")).unwrap();
        let shown = format!("{c:?}");
        assert!(
            shown.contains("http://file") && shown.contains("sk_1****cdef"),
            "{shown}"
        );
        assert!(!shown.contains("sk_1234567890abcdef"), "{shown}");
    }

    #[cfg(unix)]
    #[test]
    fn saving_through_a_symlink_writes_its_target_and_keeps_the_link() {
        let home = tempfile::tempdir().unwrap();
        let elsewhere = tempfile::tempdir().unwrap();
        let target = elsewhere.path().join("shared.json");
        fs::write(&target, "{}").unwrap();
        let link = home.path().join(file());
        std::os::unix::fs::symlink(&target, &link).unwrap();
        let mut config = Config::default();
        config.set("dev", Some("http://x".into()), None);
        config.save_at(home.path()).unwrap();
        assert!(
            fs::symlink_metadata(&link)
                .unwrap()
                .file_type()
                .is_symlink()
        );
        assert!(fs::read_to_string(&target).unwrap().contains("http://x"));
        assert_eq!(fs::read_dir(elsewhere.path()).unwrap().count(), 1);
    }

    #[test]
    fn no_url_anywhere_names_configure_and_the_variable() {
        let result = resolve_from(&Config::default(), None, None, Some("sk_var"));
        assert_eq!(
            message(result),
            format!(
                "no base URL configured. Run '{NAME} configure' or set {}_URL.",
                prefix()
            )
        );
    }

    #[test]
    fn a_missing_key_is_left_to_the_caller() {
        let c = resolve_from(&Config::default(), None, Some("http://var"), None).unwrap();
        assert_eq!(pair(&c), ("http://var", None));
    }

    #[test]
    fn variable_values_are_trimmed_and_urls_lose_trailing_slashes() {
        let url = Some(" http://var:4000// ");
        let c = resolve_from(&Config::default(), None, url, Some(" sk_var\n")).unwrap();
        assert_eq!(pair(&c), ("http://var:4000", Some("sk_var")));
    }

    #[test]
    fn failed_replacement_cleans_up_temporary_file() {
        let home = tempfile::tempdir().unwrap();
        let path = home.path().join(file());
        fs::create_dir(&path).unwrap();
        fs::write(path.join("sentinel"), "keep").unwrap();
        assert!(Config::default().save_at(home.path()).is_err());
        assert_eq!(fs::read_to_string(path.join("sentinel")).unwrap(), "keep");
        assert_eq!(fs::read_dir(home.path()).unwrap().count(), 1);
    }

    #[test]
    fn empty_existing_config_is_an_error() {
        let home = tempfile::tempdir().unwrap();
        fs::write(home.path().join(file()), "").unwrap();
        assert!(Config::load_at(home.path()).is_err());
    }

    #[test]
    fn saving_replaces_file_without_truncating_existing_readers() {
        use std::io::Read;
        let home = tempfile::tempdir().unwrap();
        let path = home.path().join(file());
        let original = br#"{"default_env":"original"}"#;
        fs::write(&path, original).unwrap();
        let mut reader = fs::File::open(&path).unwrap();
        let saved = Config::default().save_at(home.path());
        let mut bytes = Vec::new();
        reader.read_to_end(&mut bytes).unwrap();
        assert_eq!(bytes, original);
        if cfg!(windows) {
            // Windows refuses to replace a file another handle has open, so
            // the save fails and leaves the original intact instead.
            drop(reader);
            if saved.is_err() {
                assert_eq!(fs::read(&path).unwrap(), original);
                return;
            }
        }
        saved.unwrap();
        assert!(Config::load_at(home.path()).unwrap().default_env.is_none());
    }

    #[test]
    fn a_parse_error_never_echoes_a_value_from_the_file() {
        let home = tempfile::tempdir().unwrap();
        fs::write(
            home.path().join(file()),
            r#"{"environments":"sk_live_secret"}"#,
        )
        .unwrap();
        let Err(Error::Message(message)) = Config::load_at(home.path()) else {
            panic!("expected an error");
        };
        assert!(
            message.contains(&file()) && message.contains("line 1"),
            "{message}"
        );
        assert!(!message.contains("sk_live_secret"), "{message}");
    }

    #[test]
    fn short_keys_are_hidden_and_long_ones_show_four_characters_each_end() {
        assert_eq!(mask("sk_12345"), "****");
        assert_eq!(mask("sk_123456789012"), "****"); // 15 characters
        assert_eq!(mask("sk_1234567890123"), "sk_1****0123"); // 16
        assert_eq!(mask("ключ_секрет_abcd"), "ключ****abcd");
    }

    #[test]
    fn choose_prefers_nonempty_values_in_order() {
        let pick = |t, p, s, f| choose(t, p, s, f);
        assert_eq!(
            pick(Some(""), Some("p"), Some("s"), None).as_deref(),
            Some("p")
        );
        assert_eq!(
            pick(None, Some(" \n"), Some("s"), None).as_deref(),
            Some("s")
        );
        assert_eq!(pick(None, None, None, Some("f")).as_deref(), Some("f"));
        assert_eq!(pick(Some(" k \n"), None, None, None).as_deref(), Some("k"));
        assert_eq!(pick(None, None, None, None), None);
    }

    #[test]
    fn the_variable_prefix_is_the_name_in_capitals_with_underscores() {
        assert_eq!(prefix(), NAME.to_uppercase().replace('-', "_"));
        assert!(!prefix().contains('-') && !prefix().is_empty());
    }
}

//! Where the CLI finds the server and the credential to use with it.
//!
//! Named environments live in the selected JSON file. `<PREFIX>_URL` overrides
//! the stored URL. `<PREFIX>_API_KEY`, or a service account's OAuth client in
//! `<PREFIX>_CLIENT_ID` and `<PREFIX>_CLIENT_SECRET`, overrides the stored
//! credential. So a CI job can run with no config file at all.

use crate::{
    APP, NAME, args::Args, client::OAUTH_TIMEOUT, output::Error, service_client::ServiceClient,
};
use serde::{Deserialize, Serialize};
use std::{
    fs,
    io::{self, BufRead, IsTerminal, Write},
    path::{Path, PathBuf},
    time::{Duration, Instant},
};

/// Longer than a token renewal, which makes two requests, so a waiting process
/// outlasts it.
pub(crate) const LOCK_WAIT: Duration = Duration::from_secs(3 * OAUTH_TIMEOUT.as_secs());
/// How long to keep trying to replace a config file that is in use.
const SAVE_WAIT: Duration = Duration::from_secs(2);

/// The URL `configure` offers first: the app's default dev server.
pub const DEFAULT_URL: &str = APP.default_url;

#[derive(Clone, Copy)]
pub struct AppConfig {
    pub bin_name: &'static str,
    pub product_name: &'static str,
    pub env_prefix: &'static str,
    pub config_filename: &'static str,
    pub default_url: &'static str,
    pub api_prefix: &'static str,
    pub root_help: &'static str,
    pub hidden_resources: &'static [&'static str],
    pub enable_webhooks: bool,
    pub enable_agents: bool,
    /// The server's shared loopback OAuth client. `login` uses it when the
    /// server has it, and otherwise registers a client of its own.
    pub oauth_client_id: &'static str,
    /// Matches the server's `GoodBase.ServiceAccounts.Credential` prefix.
    pub service_account_key_prefix: &'static str,
    /// Matches the server's `GoodBase.Accounts.AdminApiKey` prefix.
    pub admin_key_prefix: &'static str,
}

impl AppConfig {
    pub const fn default() -> Self {
        Self {
            bin_name: env!("CARGO_PKG_NAME"),
            product_name: "GoodBase",
            env_prefix: "GOODBASE",
            config_filename: concat!(env!("CARGO_PKG_NAME"), ".json"),
            default_url: "http://localhost:4000",
            api_prefix: "/api/v1",
            root_help: include_str!("../help/root.txt"),
            hidden_resources: &[],
            enable_webhooks: true,
            enable_agents: true,
            oauth_client_id: "11111111-1111-4111-8111-111111111111",
            service_account_key_prefix: "sk_sa_",
            admin_key_prefix: "sk_adm_",
        }
    }
}

impl Default for AppConfig {
    fn default() -> Self {
        Self::default()
    }
}

#[derive(Default, Deserialize, Serialize)]
pub struct Config {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub default_account: Option<String>,
    pub default_env: Option<String>,
    pub environments: Option<Vec<Environment>>,
}
#[derive(Clone, Deserialize, Serialize)]
pub struct Environment {
    pub name: String,
    pub base_url: Option<String>,
    pub api_key: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub oauth: Option<Login>,
    /// The client this CLI registered, kept while signed out.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub oauth_client: Option<OauthClient>,
}

#[derive(Clone, Deserialize, Serialize)]
pub struct OauthClient {
    pub base_url: String,
    pub client_id: String,
}

impl Environment {
    pub(crate) fn registered_client(&self, base: &str) -> Option<&str> {
        let login = self.oauth.as_ref().map(|l| (&l.base_url, &l.client_id));
        let kept = self
            .oauth_client
            .as_ref()
            .map(|c| (&c.base_url, &c.client_id));
        login
            .into_iter()
            .chain(kept)
            .find(|(url, _)| *url == base)
            .map(|(_, id)| id.as_str())
    }
}

/// A person's sign-in. It has no `Debug`, so its tokens cannot be printed.
#[derive(Clone, Deserialize, Serialize)]
pub struct Login {
    /// The server that issued the tokens, and the only one they are sent to.
    pub base_url: String,
    pub client_id: String,
    pub access_token: String,
    pub refresh_token: Option<String>,
    /// Unix time in seconds.
    pub expires_at: u64,
    pub scopes: Vec<String>,
    pub grant_id: Option<String>,
    /// The account chosen at sign-in, used unless another one is selected.
    pub account: Option<String>,
}

/// A sign-in and where it is stored, so that renewed tokens can be saved.
#[derive(Clone)]
pub struct StoredLogin {
    pub(crate) path: PathBuf,
    pub(crate) env: String,
    pub(crate) login: Login,
}

/// What a request needs: where to send it, and the credential, if any.
/// `client::Client::auth` turns it into what to send.
pub struct Connection {
    pub account: Option<String>,
    pub base_url: String,
    /// A fixed key or token. It wins over `login`, which is then `None`.
    pub api_key: Option<String>,
    /// A service account's OAuth client. The other credentials are then `None`.
    pub(crate) service_client: Option<ServiceClient>,
    pub login: Option<StoredLogin>,
    /// Set when there is a stored API key for another URL than `base_url`:
    /// that URL, if one was stored.
    withheld: Option<Option<String>>,
}
impl Connection {
    pub(crate) fn has_credential(&self) -> bool {
        self.api_key.is_some()
            || self.service_client.is_some()
            || self.login.is_some()
            || self.withheld.is_some()
    }
    pub(crate) fn withheld_key(&self) -> Option<Error> {
        let owner = match self.withheld.as_ref()? {
            Some(url) => format!("belongs to {url}"),
            None => "was stored without a URL".into(),
        };
        Some(
            format!(
                "the stored API key {owner} and is not sent to {}. Set {}_API_KEY too, or select \
                 another environment with --env.",
                self.base_url,
                prefix()
            )
            .into(),
        )
    }
    /// Whether no person is behind the credential: an API key, or a service
    /// account's OAuth client. `<PREFIX>_API_KEY` may also hold a person's
    /// OAuth access token.
    pub fn uses_api_key(&self) -> bool {
        self.service_client.is_some() || self.api_key.as_deref().is_some_and(is_api_key)
    }
    /// A service account's key or OAuth client works in its own account only.
    pub fn uses_service_account(&self) -> bool {
        self.service_client.is_some()
            || self
                .api_key
                .as_deref()
                .is_some_and(|key| key.starts_with(APP.service_account_key_prefix))
    }
    /// For handlers that cannot run without an explicit target account.
    pub fn require_account(&self) -> Result<&str, Error> {
        self.account.as_deref().ok_or_else(|| {
            if self.uses_service_account() {
                format!(
                    "this command needs an account slug, which a service account cannot \
                     select. Sign in with '{NAME} login'."
                )
            } else if self.uses_api_key() {
                "select an account with --account. Account defaults are ignored for API keys."
                    .into()
            } else {
                format!(
                    "select an account with --account, {}_ACCOUNT or default_account.",
                    prefix()
                )
            }
            .into()
        })
    }
}

// A product may configure other key prefixes, so any prefix ending in '_' that
// is followed by 43 base64url characters counts. OAuth access tokens are
// alphanumeric and never match.
fn is_api_key(token: &str) -> bool {
    if token.starts_with(APP.service_account_key_prefix) || token.starts_with(APP.admin_key_prefix)
    {
        return true;
    }
    let Some((prefix, suffix)) = token.as_bytes().split_last_chunk::<43>() else {
        return false;
    };
    prefix.ends_with(b"_")
        && prefix
            .iter()
            .all(|b| b.is_ascii_alphanumeric() || *b == b'_')
        && suffix
            .iter()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
}

/// Shows the key masked, so it cannot leak through a debug print.
impl std::fmt::Debug for Connection {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Connection")
            .field("base_url", &self.base_url)
            .field("api_key", &self.api_key.as_deref().map(mask))
            .field(
                "service_client",
                &self.service_client.as_ref().map(|client| &client.id),
            )
            .field("signed_in", &self.login.is_some())
            .finish_non_exhaustive()
    }
}

fn file() -> String {
    format!(".{}", APP.config_filename)
}
/// The prefix of the environment variables: `goodbase` reads `GOODBASE_URL`.
pub fn prefix() -> String {
    APP.env_prefix.to_owned()
}
pub(crate) fn variable(suffix: &str) -> (String, Option<String>) {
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
pub(crate) fn clean(value: Option<&str>) -> Option<&str> {
    value.map(str::trim).filter(|value| !value.is_empty())
}

fn config_is_optional(args: &Args<'_>, url: Option<&str>, has_credential: bool) -> bool {
    args.flag("--env").is_none()
        && explicit_path(args).is_none()
        && clean(url).is_some()
        && has_credential
}

/// The connection for a request: `env` (the `--env` option) or the default
/// environment, with each environment variable overriding its stored value.
pub fn resolve(args: &Args<'_>) -> Result<Connection, Error> {
    connect(args, true)
}

pub(crate) fn resolve_public(args: &Args<'_>) -> Result<Connection, Error> {
    connect(args, false)
}

fn connect(args: &Args<'_>, needs_credential: bool) -> Result<Connection, Error> {
    let env = args.flag("--env");
    let (_, url) = variable("URL");
    let (_, key) = variable("API_KEY");
    let key = clean(key.as_deref());
    let client = match ServiceClient::given(args, key.is_some()) {
        Err(_) if !needs_credential => None,
        given => given?,
    };
    let key = key.filter(|_| client.is_none());
    let config = if config_is_optional(args, url.as_deref(), key.is_some() || client.is_some()) {
        Config::load(args).unwrap_or_default()
    } else {
        Config::load(args)?
    };
    let mut connection = resolve_from(&config, env, url.as_deref(), key, client)?;
    if let Some(stored) = &mut connection.login {
        stored.path = config_path(args)?;
    }
    if let Some(client) = &mut connection.service_client {
        client.cache = config_path(args).ok().map(|path| {
            let mut path = path.into_os_string();
            path.push(".tokens");
            path.into()
        });
    }
    let explicit = match args.flag("--account") {
        Some(value) => Some(clean(Some(value)).ok_or("--account requires a non-empty slug.")?),
        None => None,
    };
    if explicit.is_some() && connection.uses_service_account() {
        return Err("a service account works in its own account only. Omit --account.".into());
    }
    // The server refuses the account header from a service account, and an
    // admin key names an account only where the caller means to.
    connection.account = if connection.uses_api_key() {
        explicit.map(str::to_owned)
    } else {
        let (_, variable) = variable("ACCOUNT");
        explicit
            .or(clean(variable.as_deref()))
            .map(str::to_owned)
            .or(connection.account)
    };
    Ok(connection)
}

fn explicit_path(args: &Args<'_>) -> Option<PathBuf> {
    args.flag("--config")
        .map(PathBuf::from)
        .or_else(|| clean(variable("CONFIG").1.as_deref()).map(PathBuf::from))
}

pub(crate) fn config_path(args: &Args<'_>) -> Result<PathBuf, Error> {
    if let Some(path) = explicit_path(args) {
        return Ok(path);
    }
    let home = home();
    let legacy = home.as_ref().ok().map(|h| h.join(file()));
    if let Some(path) = &legacy
        && path.try_exists()?
    {
        return Ok(path.clone());
    }
    let root = match std::env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
    {
        Some(path) => path,
        None => home?.join(".config"),
    };
    let xdg = root.join(NAME).join("config.json");
    if xdg.try_exists()? {
        return Ok(xdg);
    }
    Ok(legacy.unwrap_or(xdg))
}

fn resolve_from(
    config: &Config,
    env: Option<&str>,
    url_var: Option<&str>,
    key_var: Option<&str>,
    service_client: Option<ServiceClient>,
) -> Result<Connection, Error> {
    // The default environment is only looked up when one of its values is
    // needed: a named one must always exist.
    let given = clean(key_var).is_some() || service_client.is_some();
    let overridden = clean(url_var).is_some() && given;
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
    let login = stored.filter(|_| !given).and_then(|env| {
        Some(StoredLogin {
            path: PathBuf::new(),
            env: env.name.clone(),
            login: env.oauth.clone()?,
        })
    });
    // A stored key is for the server it was stored with, like a sign-in.
    let stored_key = stored
        .filter(|_| login.is_none() && !given)
        .and_then(|env| Some((clean(env.api_key.as_deref())?, env.base_url.as_deref())));
    let (stored_key, withheld) = match stored_key {
        Some((key, Some(url))) if same_url(url, &base_url) => (Some(key), None),
        Some((_, url)) => (None, Some(clean(url).map(str::to_owned))),
        None => (None, None),
    };
    let api_key = clean(key_var).or(stored_key).map(str::to_owned);
    let account = clean(login.as_ref().and_then(|s| s.login.account.as_deref()))
        .or(clean(config.default_account.as_deref()))
        .map(str::to_owned);
    Ok(Connection {
        account,
        base_url,
        api_key,
        service_client,
        login,
        withheld,
    })
}

fn same_url(a: &str, b: &str) -> bool {
    a.trim().trim_end_matches('/') == b.trim().trim_end_matches('/')
}

/// Replaces `target` with `file`. Windows refuses while another process has
/// the file open, if only to read it, so a refusal that `busy` recognizes is
/// tried again for a while.
fn replace(
    mut file: tempfile::NamedTempFile,
    target: &Path,
    busy: impl Fn(&io::Error) -> bool,
) -> io::Result<()> {
    let started = Instant::now();
    loop {
        match file.persist(target) {
            Ok(_) => return Ok(()),
            Err(failed) if busy(&failed.error) && started.elapsed() < SAVE_WAIT => {
                file = failed.file;
                std::thread::sleep(Duration::from_millis(20));
            }
            Err(failed) => return Err(failed.error),
        }
    }
}

fn in_use(error: &io::Error) -> bool {
    const ERROR_ACCESS_DENIED: i32 = 5;
    const ERROR_SHARING_VIOLATION: i32 = 32;
    const ERROR_LOCK_VIOLATION: i32 = 33;
    cfg!(windows)
        && matches!(
            error.raw_os_error(),
            Some(ERROR_ACCESS_DENIED | ERROR_SHARING_VIOLATION | ERROR_LOCK_VIOLATION)
        )
}

pub(crate) fn save_private(path: &Path, bytes: &[u8]) -> Result<(), Error> {
    let failed = |e: io::Error| format!("could not save {}: {e}", path.display());
    let target = target(path).map_err(failed)?;
    let dir = target
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    fs::create_dir_all(dir).map_err(failed)?;
    // A same-directory temporary file keeps replacement on one filesystem.
    // NamedTempFile creates private (0600) files and removes them on failure.
    let mut file = tempfile::NamedTempFile::new_in(dir).map_err(failed)?;
    file.write_all(bytes).map_err(failed)?;
    file.as_file().sync_all().map_err(failed)?;
    replace(file, &target, in_use).map_err(failed)?;
    // Syncing the directory makes the rename durable. The file is
    // already saved, so a failure here is not a failed save.
    #[cfg(unix)]
    let _ = fs::File::open(dir).and_then(|dir| dir.sync_all());
    Ok(())
}

/// The file itself: a config that is a symlink (kept in a dotfiles folder,
/// say) stays one, and the file it points at is the one replaced and locked.
fn target(path: &Path) -> io::Result<PathBuf> {
    match fs::symlink_metadata(path) {
        Ok(meta) if meta.file_type().is_symlink() => fs::canonicalize(path),
        _ => Ok(path.to_owned()),
    }
}

/// Keeps every other process from changing the config until it is dropped.
/// Tokens are replaced on use, so a lost update would end the sign-in. The
/// lock is a file of its own because saving replaces the config file, and it
/// stays behind because removing it would let two processes hold it.
pub(crate) struct Lock {
    _file: fs::File,
}
pub(crate) fn lock(path: &Path) -> Result<Lock, Error> {
    let failed = |e: io::Error| format!("could not lock {}: {e}", path.display());
    let target = target(path).map_err(failed)?;
    if let Some(dir) = target.parent().filter(|p| !p.as_os_str().is_empty()) {
        fs::create_dir_all(dir).map_err(failed)?;
    }
    let mut name = target.into_os_string();
    name.push(".lock");
    let mut options = fs::OpenOptions::new();
    options.create(true).truncate(false).write(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    let file = options.open(name).map_err(failed)?;
    let started = Instant::now();
    loop {
        match file.try_lock() {
            Ok(()) => return Ok(Lock { _file: file }),
            Err(fs::TryLockError::WouldBlock) if started.elapsed() < LOCK_WAIT => {
                std::thread::sleep(Duration::from_millis(50));
            }
            Err(error) => return Err(failed(error.into()).into()),
        }
    }
}

impl Config {
    pub fn load(args: &Args) -> Result<Self, Error> {
        Self::load_at(&config_path(args)?)
    }
    pub(crate) fn load_at(path: &Path) -> Result<Self, Error> {
        match fs::read(path) {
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
    pub(crate) fn save_at(&self, path: &Path) -> Result<(), Error> {
        let bytes = serde_json::to_vec_pretty(self).map_err(|e| e.to_string())?;
        save_private(path, &bytes)
    }

    pub(crate) fn get(&self, name: &str) -> Option<&Environment> {
        self.environments
            .as_ref()?
            .iter()
            .find(|env| env.name == name)
    }
    pub(crate) fn get_mut(&mut self, name: &str) -> Option<&mut Environment> {
        self.environments
            .as_mut()?
            .iter_mut()
            .find(|env| env.name == name)
    }
    /// Changes the given values. A stored key does not follow a new URL: it is
    /// removed unless `key` replaces it, and the returned note says so.
    pub(crate) fn set(
        &mut self,
        name: &str,
        url: Option<String>,
        key: Option<String>,
    ) -> Option<String> {
        let mut note = None;
        let url = url.map(|url| url.trim_end_matches('/').to_owned());
        let envs = self.environments.get_or_insert_default();
        if let Some(env) = envs.iter_mut().find(|e| e.name == name) {
            if let Some(url) = url {
                let old = env.base_url.replace(url.clone()).unwrap_or_default();
                if key.is_none()
                    && !same_url(&old, &url)
                    && clean(env.api_key.take().as_deref()).is_some()
                {
                    let owner = clean(Some(&old))
                        .map(|old| format!(" for {old}"))
                        .unwrap_or_default();
                    note = Some(format!(
                        "the API key stored{owner} was removed, because environment '{name}' now \
                         uses {url}."
                    ));
                }
            }
            if key.is_some() {
                env.api_key = key;
            }
        } else {
            envs.push(Environment {
                name: name.into(),
                base_url: url,
                api_key: key,
                oauth: None,
                oauth_client: None,
            });
        }
        if self.default_env.is_none() {
            self.default_env = Some(name.into());
        }
        note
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
    let mut text = format!(
        "Environment: {}\n  URL:     {}\n  API Key: {}\n",
        env.name,
        env.base_url.as_deref().unwrap_or("(not set)"),
        env.api_key
            .as_deref()
            .map_or_else(|| "(not set)".into(), mask)
    );
    if let Some(login) = &env.oauth {
        text += &format!(
            "  Sign-in: {} at {}\n",
            login.scopes.join(" "),
            login.base_url
        );
        if let Some(account) = &login.account {
            text += &format!("  Account: {account}\n");
        }
        if let Some(grant) = &login.grant_id {
            text += &format!("  Grant:   {grant}\n");
        }
    }
    text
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
    let (id_name, id) = variable("CLIENT_ID");
    let (secret_name, secret) = variable("CLIENT_SECRET");
    if let Some(id) = clean(id.as_deref()) {
        lines += &format!("  {id_name}: {id}\n");
    }
    if clean(secret.as_deref()).is_some() {
        lines += &format!("  {secret_name}: (set)\n");
    }
    if lines.is_empty() {
        return lines;
    }
    format!("Overrides:\n{lines}")
}
fn show_all(args: &Args<'_>) -> Result<(), Error> {
    let config = Config::load(args)?;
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
    let path = config_path(args)?;
    let stored = Config::load_at(&path)?;
    let old = stored.get(name);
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
    let key = choose(args.flag("--api-key"), Some(&key_input), None, None);
    // Read again under the lock: another process may have renewed a token
    // while the prompts were open.
    let lock = lock(&path)?;
    let mut config = Config::load_at(&path)?;
    let dropped_key = config.set(name, url, key);
    config.save_at(&path)?;
    drop(lock);
    let mut saved = format!("Configuration saved for environment '{name}'.\n");
    if let Some(note) = dropped_key {
        saved += &format!("Note: {note}\n");
    }
    let env = config.get(name);
    let keyless = clean(env.and_then(|env| env.api_key.as_deref())).is_none();
    if let Some(login) = env.and_then(|env| env.oauth.as_ref()) {
        if env.and_then(|env| env.base_url.as_ref()) != Some(&login.base_url) {
            saved += &format!(
                "The sign-in belongs to {}. Run '{NAME} login' to sign in to the new URL{}.\n",
                login.base_url,
                if keyless {
                    String::new()
                } else {
                    format!(", or '{NAME} logout' to use the API key")
                }
            );
        } else if !keyless {
            saved += &format!(
                "The sign-in is used instead of the API key until you run '{NAME} logout'.\n"
            );
        }
    } else if keyless {
        let env = if name == "default" {
            String::new()
        } else {
            format!(" --env {name}")
        };
        saved += &format!(
            "No API key is set. Sign in with '{NAME} login{env}', or add a key with '{NAME} configure{env} --api-key <key>'.\n"
        );
    }
    crate::output::write(saved)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn stored() -> Config {
        Config {
            default_account: None,
            default_env: Some("dev".into()),
            environments: Some(vec![Environment {
                name: "dev".into(),
                base_url: Some("http://file".into()),
                api_key: Some("sk_file".into()),
                oauth: None,
                oauth_client: None,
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
        let c = resolve_from(&stored(), None, None, None, None).unwrap();
        assert_eq!(pair(&c), ("http://file", Some("sk_file")));
    }

    #[test]
    fn a_url_variable_takes_the_stored_key_only_for_its_own_url() {
        let c = resolve_from(&stored(), None, Some("http://var"), None, None).unwrap();
        assert_eq!(pair(&c), ("http://var", None));
        let c = resolve_from(&stored(), None, Some("http://file/"), None, None).unwrap();
        assert_eq!(pair(&c), ("http://file", Some("sk_file")));
        let c = resolve_from(&stored(), None, None, Some("sk_var"), None).unwrap();
        assert_eq!(pair(&c), ("http://file", Some("sk_var")));
    }

    #[test]
    fn both_variables_need_no_config() {
        let c = resolve_from(
            &Config::default(),
            None,
            Some("http://var"),
            Some("sk_var"),
            None,
        )
        .unwrap();
        assert_eq!(pair(&c), ("http://var", Some("sk_var")));
    }

    #[test]
    fn empty_variables_count_as_unset() {
        let c = resolve_from(&stored(), None, Some(""), Some(""), None).unwrap();
        assert_eq!(pair(&c), ("http://file", Some("sk_file")));
    }

    #[test]
    fn a_missing_named_environment_is_an_error_even_with_variables() {
        let result = resolve_from(
            &stored(),
            Some("nope"),
            Some("http://var"),
            Some("sk_var"),
            None,
        );
        assert_eq!(message(result), "no environment 'nope' found.");
    }

    #[test]
    fn a_stale_default_environment_is_an_error() {
        let config = Config {
            default_account: None,
            default_env: Some("gone".into()),
            environments: Some(vec![]),
        };
        let result = resolve_from(&config, None, None, None, None);
        assert_eq!(message(result), "no environment 'gone' found.");
    }

    #[test]
    fn a_stale_default_environment_does_not_matter_with_both_variables() {
        let config = Config {
            default_account: None,
            default_env: Some("gone".into()),
            environments: Some(vec![]),
        };
        let c = resolve_from(&config, None, Some("http://var"), Some("sk_var"), None).unwrap();
        assert_eq!(pair(&c), ("http://var", Some("sk_var")));
        // One variable alone still needs the environment for the other value.
        let result = resolve_from(&config, None, Some("http://var"), None, None);
        assert_eq!(message(result), "no environment 'gone' found.");
    }

    #[test]
    fn a_connection_never_shows_its_key_when_debug_printed() {
        let c = resolve_from(&stored(), None, None, Some("sk_1234567890abcdef"), None).unwrap();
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
        config.save_at(&home.path().join(file())).unwrap();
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
        let result = resolve_from(&Config::default(), None, None, Some("sk_var"), None);
        assert_eq!(
            message(result),
            format!(
                "no base URL configured. Run '{NAME} configure' or set {}_URL.",
                prefix()
            )
        );
    }

    #[test]
    fn account_is_optional_until_required() {
        let mut config = stored();
        let conn = resolve_from(&config, None, None, None, None).unwrap();
        assert!(conn.require_account().is_err());
        config.default_account = Some("team".into());
        let conn = resolve_from(&config, None, None, None, None).unwrap();
        assert_eq!(conn.require_account().unwrap(), "team");
    }

    #[test]
    fn an_api_key_needs_the_option_that_works_for_it() {
        let mut config = stored();
        config.default_account = Some("team".into());
        let ask = |key: &str| {
            let mut conn = resolve_from(&config, None, None, Some(key), None).unwrap();
            // As `resolve` leaves it for an API key.
            conn.account = None;
            match conn.require_account() {
                Err(Error::Message(message)) => message,
                other => panic!("expected an error message, got {other:?}"),
            }
        };
        let admin = ask("sk_adm_x");
        assert!(admin.contains("--account"), "{admin}");
        assert!(!admin.contains("_ACCOUNT") && !admin.contains("default_account"));
        let service = ask("sk_sa_x");
        assert!(service.contains("service account"), "{service}");
        assert!(!service.contains("--account"), "{service}");
        assert!(ask("oauth").contains("default_account"));
    }

    #[test]
    fn a_missing_key_is_left_to_the_caller() {
        let c = resolve_from(&Config::default(), None, Some("http://var"), None, None).unwrap();
        assert_eq!(pair(&c), ("http://var", None));
    }

    #[test]
    fn variable_values_are_trimmed_and_urls_lose_trailing_slashes() {
        let url = Some(" http://var:4000// ");
        let c = resolve_from(&Config::default(), None, url, Some(" sk_var\n"), None).unwrap();
        assert_eq!(pair(&c), ("http://var:4000", Some("sk_var")));
    }

    #[test]
    fn failed_replacement_cleans_up_temporary_file() {
        let home = tempfile::tempdir().unwrap();
        let path = home.path().join(file());
        fs::create_dir(&path).unwrap();
        fs::write(path.join("sentinel"), "keep").unwrap();
        assert!(
            Config::default()
                .save_at(&home.path().join(file()))
                .is_err()
        );
        assert_eq!(fs::read_to_string(path.join("sentinel")).unwrap(), "keep");
        assert_eq!(fs::read_dir(home.path()).unwrap().count(), 1);
    }

    #[test]
    fn replacing_a_busy_file_is_tried_again() {
        let home = tempfile::tempdir().unwrap();
        let path = home.path().join("config");
        let attempt = |busy: bool| {
            let file = tempfile::NamedTempFile::new_in(home.path()).unwrap();
            replace(file, &path, move |_| busy)
        };
        // A directory cannot be replaced until it is gone.
        fs::create_dir(&path).unwrap();
        assert!(attempt(false).is_err());
        std::thread::scope(|scope| {
            scope.spawn(|| {
                std::thread::sleep(Duration::from_millis(100));
                fs::remove_dir(&path).unwrap();
            });
            attempt(true).unwrap();
        });
        assert!(path.is_file());
        assert!(!in_use(&io::ErrorKind::NotFound.into()));
    }

    #[test]
    fn empty_existing_config_is_an_error() {
        let home = tempfile::tempdir().unwrap();
        fs::write(home.path().join(file()), "").unwrap();
        assert!(Config::load_at(&home.path().join(file())).is_err());
    }

    #[test]
    fn saving_replaces_file_without_truncating_existing_readers() {
        use std::io::Read;
        let home = tempfile::tempdir().unwrap();
        let path = home.path().join(file());
        let original = br#"{"default_env":"original"}"#;
        fs::write(&path, original).unwrap();
        let mut reader = fs::File::open(&path).unwrap();
        let saved = Config::default().save_at(&home.path().join(file()));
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
        assert!(
            Config::load_at(&home.path().join(file()))
                .unwrap()
                .default_env
                .is_none()
        );
    }

    #[test]
    fn a_parse_error_never_echoes_a_value_from_the_file() {
        let home = tempfile::tempdir().unwrap();
        fs::write(
            home.path().join(file()),
            r#"{"environments":"sk_live_secret"}"#,
        )
        .unwrap();
        let Err(Error::Message(message)) = Config::load_at(&home.path().join(file())) else {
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
    fn variable_prefix_comes_from_product_config() {
        assert_eq!(prefix(), APP.env_prefix.to_owned());
        assert!(!prefix().contains('-') && !prefix().is_empty());
    }
}

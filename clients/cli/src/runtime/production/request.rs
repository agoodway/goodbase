use crate::{
    args::Args,
    config::{self, Config, StoredLogin},
    oauth::{self, Unusable},
    request::encode,
};
use chrono::{DateTime, SecondsFormat, TimeDelta, Utc};
use std::{collections::HashMap, path::PathBuf, time::SystemTime};
use ureq::http::{HeaderValue, uri::Authority};

pub(super) fn label(s: &str) -> bool {
    s.len() <= 96 && s.starts_with(|c: char| c.is_ascii_alphanumeric()) && token(s)
}

pub(super) fn token(s: &str) -> bool {
    (1..=2048).contains(&s.len())
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-'))
}

fn hex(s: &str) -> bool {
    s.bytes()
        .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

pub(super) use crate::runtime::handle;

pub(super) fn observation(s: &str) -> bool {
    s.strip_prefix("obs_")
        .and_then(|s| s.split_once('_'))
        .is_some_and(|(epoch, trial)| handle(epoch, "") && handle(trial, ""))
}

pub(super) fn uuid(s: &str) -> bool {
    s.split('-')
        .map(|part| if hex(part) { part.len() } else { 0 })
        .eq([8, 4, 4, 4, 12])
}

pub(super) fn build(s: &str) -> bool {
    (1..=128).contains(&s.len())
        && s != "unknown"
        && s.bytes().all(|b| {
            b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b':' | b'@' | b'+' | b'-')
        })
}

/// A whole UTC minute, written exactly as `YYYY-MM-DDTHH:MM:00Z`.
fn minute(s: &str) -> Option<DateTime<Utc>> {
    let at = DateTime::parse_from_rfc3339(s).ok()?.to_utc();
    (s.ends_with(":00Z") && at.to_rfc3339_opts(SecondsFormat::Secs, true) == s).then_some(at)
}

/// A dotted lowercase name, such as `orders.checkout`.
fn operation(s: &str) -> bool {
    s.len() <= 80
        && s.split('.').all(|part| {
            !part.is_empty()
                && part
                    .bytes()
                    .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
        })
}

fn revision(s: &str) -> Option<u32> {
    (!s.starts_with('0') && s.bytes().all(|b| b.is_ascii_digit()))
        .then(|| s.parse().ok())?
        .filter(|n| *n <= i32::MAX as u32)
}

pub(super) fn outcome(s: &str) -> bool {
    matches!(
        s,
        "success"
            | "accepted"
            | "invalid"
            | "rejected"
            | "cancelled"
            | "failed"
            | "unknown"
            | "exception"
    )
}

/// One operation's examples in a half-open window of closed UTC minutes.
pub(super) struct Window<'a> {
    pub operation: &'a str,
    pub revision: u32,
    pub outcome: Option<&'a str>,
    pub build: Option<&'a str>,
    pub from: &'a str,
    pub to: &'a str,
}

impl<'a> Window<'a> {
    fn take(flags: &mut HashMap<&str, &'a str>) -> Option<Self> {
        let window = Self {
            operation: flags.remove("--operation").filter(|s| operation(s))?,
            revision: flags.remove("--revision").map_or(Some(1), revision)?,
            outcome: flags.remove("--outcome"),
            build: flags.remove("--build"),
            from: flags.remove("--from")?,
            to: flags.remove("--to")?,
        };
        if !window.outcome.is_none_or(outcome) || !window.build.is_none_or(build) {
            return None;
        }
        let (from, to) = (minute(window.from)?, minute(window.to)?);
        (from < to && to - from <= TimeDelta::days(7) && to <= SystemTime::now().into())
            .then_some(window)
    }

    fn path(&self) -> String {
        let mut path = format!(
            "/operation-examples?operation={}&revision={}",
            self.operation, self.revision
        );
        for (key, value) in [
            ("outcome", self.outcome),
            ("build", self.build),
            ("from", Some(self.from)),
            ("to", Some(self.to)),
        ] {
            if let Some(value) = value {
                path.push_str(&format!("&{key}={}", encode(value)));
            }
        }
        path
    }
}

pub(super) struct Read<'a> {
    pub operation: &'a str,
    pub env: &'a str,
    pub account: Option<&'a str>,
    pub deployment: &'a str,
    pub reason: &'a str,
    pub node: Option<&'a str>,
    pub id: Option<&'a str>,
    pub action: Option<&'a str>,
    pub occurrence: Option<&'a str>,
    pub window: Option<Window<'a>>,
    pub limit: usize,
    pub path: String,
}

impl<'a> Read<'a> {
    pub fn parse(operation: &'a str, args: &'a [String]) -> Option<Self> {
        if args.iter().map(|s| s.len() + 1).sum::<usize>() + operation.len() > 4096 {
            return None;
        }
        let args = crate::runtime::Arguments::parse(operation, args).ok()?;
        let id = args.id;
        let mut flags = args.flags.into_iter().collect::<HashMap<_, _>>();
        let env = flags.remove("--env").filter(|s| label(s))?;
        let account = flags.remove("--account");
        if account.is_some_and(|s| !label(s)) {
            return None;
        }
        let deployment = flags.remove("--deployment").filter(|s| label(s))?;
        let reason = flags
            .remove("--reason")
            .filter(|s| matches!(*s, "incident" | "investigation" | "verification"))?;
        let node = flags.remove("--node");
        if node.is_some_and(|s| !handle(s, "ri_")) {
            return None;
        }
        let window = if operation == "operation-examples" {
            if reason != "investigation" {
                return None;
            }
            Some(Window::take(&mut flags)?)
        } else {
            None
        };
        let mut path = match (operation, node, id) {
            ("nodes", None, None) => "/nodes".into(),
            ("observations", Some(n), None) => format!("/nodes/{n}/observations"),
            ("observation", Some(n), Some(i)) if observation(i) => {
                format!("/nodes/{n}/observations/{i}")
            }
            ("incidents", None, None) => "/incidents".into(),
            ("incident", None, Some(i)) if handle(i, "inc_") => format!("/incidents/{i}"),
            ("operation-examples", None, None) => window.as_ref()?.path(),
            _ => return None,
        };
        let mut limit = 10;
        let mut action = None;
        let mut occurrence = None;
        if id.is_none() {
            let mut separator = if window.is_some() { '&' } else { '?' };
            for flag in ["--action", "--occurrence", "--limit", "--cursor"] {
                let Some(value) = flags.remove(flag) else {
                    continue;
                };
                let key = flag.strip_prefix("--")?;
                match key {
                    "action" if operation != "nodes" && label(value) => action = Some(value),
                    "occurrence" if operation == "incidents" && uuid(value) => {
                        occurrence = Some(value)
                    }
                    "limit"
                        if !value.starts_with('0') && value.bytes().all(|b| b.is_ascii_digit()) =>
                    {
                        limit = value.parse().ok().filter(|n| (1..=25).contains(n))?;
                    }
                    "cursor"
                        if operation != "nodes" && (window.is_none() || !value.contains('.')) => {}
                    _ => return None,
                }
                if !token(value) {
                    return None;
                }
                path.push_str(&format!("{separator}{key}={value}"));
                separator = '&';
            }
        }
        flags.is_empty().then_some(Self {
            operation: super::wire(operation),
            env,
            account,
            deployment,
            reason,
            node,
            id,
            action,
            occurrence,
            window,
            limit,
            path,
        })
    }
}

pub(super) struct Target {
    pub origin: String,
    pub account: HeaderValue,
    pub auth: HeaderValue,
}

impl Target {
    pub fn load(name: &str, account: Option<&str>) -> Result<Self, &'static str> {
        let stored = Self::select(
            name,
            |suffix| std::env::var_os(format!("{}_{suffix}", crate::APP.env_prefix)).is_some(),
            || {
                let path = config::config_path(&Args::parse(&[])).ok()?;
                let config = Config::load_at(&path).ok()?;
                Some((path, config))
            },
        )
        .ok_or("configuration")?;
        let account = Self::account(&stored, account).ok_or("configuration")?;
        let http = oauth::Http::new(
            super::config(crate::client::OAUTH_TIMEOUT)
                .build()
                .new_agent(),
            Default::default(),
        );
        Self::sign_in(&http, &stored, account)
    }

    /// The account to read: the one named on the command, or the sign-in's own.
    /// A superadmin may read an account that signing in to it would refuse.
    pub(super) fn account<'a>(stored: &'a StoredLogin, named: Option<&'a str>) -> Option<&'a str> {
        named
            .or(stored.login.account.as_deref())
            .filter(|s| label(s))
    }

    pub(super) fn sign_in(
        http: &oauth::Http,
        stored: &StoredLogin,
        account: &str,
    ) -> Result<Self, &'static str> {
        let token =
            oauth::access_token(http, stored, &stored.login.base_url).map_err(|why| match why {
                Unusable::SignIn(_) => "unauthenticated",
                Unusable::Failed(_) => "transport_error",
            })?;
        Self::new(stored, &token, account).ok_or("configuration")
    }

    /// The sign-in for production reads: a person's, with `api:read` alone,
    /// in one environment that nothing overrides.
    pub(super) fn select(
        name: &str,
        overridden: impl Fn(&str) -> bool,
        load: impl FnOnce() -> Option<(PathBuf, Config)>,
    ) -> Option<StoredLogin> {
        if [
            "URL",
            "ACCOUNT",
            "API_KEY",
            "CLIENT_ID",
            "CLIENT_SECRET",
            "CONFIG",
            "TIMEOUT",
            "HEADER",
        ]
        .into_iter()
        .any(overridden)
        {
            return None;
        }
        let (path, config) = load()?;
        if config.default_account.is_some() {
            return None;
        }
        let mut matches = config.environments?.into_iter().filter(|e| e.name == name);
        let env = matches.next()?;
        if matches.next().is_some() {
            return None;
        }
        let url = env.base_url?;
        let origin = url.strip_suffix('/').unwrap_or(&url);
        let raw = origin.strip_prefix("https://")?;
        let authority: Authority = raw.parse().ok()?;
        if raw.len() > 255
            || raw.contains(['@', '%', '\\', '#', '?', '/'])
            || authority.host().is_empty()
            || raw.contains('*')
            || (authority.host() != raw && !matches!(authority.port_u16(), Some(1..)))
        {
            return None;
        }
        let login = env.oauth?;
        if login.base_url != origin || login.scopes != ["api:read"] {
            return None;
        }
        Some(StoredLogin {
            path,
            env: env.name,
            login,
        })
    }

    pub(super) fn new(stored: &StoredLogin, access_token: &str, account: &str) -> Option<Self> {
        if access_token.len() > 512 || !token(access_token) {
            return None;
        }
        let mut auth = HeaderValue::from_str(&format!("Bearer {access_token}")).ok()?;
        auth.set_sensitive(true);
        Some(Self {
            origin: stored.login.base_url.clone(),
            account: HeaderValue::from_str(account).ok()?,
            auth,
        })
    }
}

//! Acting as a service account with its OAuth client: the `client_credentials`
//! grant, and a file that keeps the short-lived access tokens between commands.

use crate::{
    args::Args,
    config::{self, clean, prefix, variable},
    oauth::{self, Body, Http},
    output::Error,
};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use goodbase_client::{ApiError, BoxFuture, StaticTokenProvider, TokenProvider, TokenRefresher};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    fs,
    path::{Path, PathBuf},
    sync::Arc,
};

/// Accepted by every command that sends a credential.
pub(crate) const FLAGS: [&str; 3] = ["--client-id", "--client-secret", "--client-scopes"];

/// A service account's OAuth client. It has no `Debug`, so its secret cannot
/// be printed.
#[derive(Clone)]
pub(crate) struct ServiceClient {
    pub(crate) id: String,
    secret: String,
    /// Sorted, so the same set always finds the same cached token.
    scopes: Vec<String>,
    /// `None` when there is no place to keep tokens.
    pub(crate) cache: Option<PathBuf>,
}

#[derive(Default, Deserialize, Serialize)]
struct Cache {
    tokens: Vec<Cached>,
}

#[derive(Deserialize, Serialize)]
struct Cached {
    /// The server that issued the token, and the only one it is sent to.
    base_url: String,
    client_id: String,
    scopes: Vec<String>,
    access_token: String,
    /// Unix time in seconds.
    expires_at: u64,
    /// Ties the token to the secret it was issued for, so a wrong or changed
    /// secret does not find it.
    #[serde(default)]
    proof: String,
}

pub(crate) struct Token {
    pub(crate) value: String,
    /// Whether it came from the file, so it may have been revoked since.
    pub(crate) cached: bool,
}

impl ServiceClient {
    /// The client named by the options and variables. Options win over every
    /// variable. An API key variable (`has_key`) wins over the client variables.
    pub(crate) fn given(args: &Args<'_>, has_key: bool) -> Result<Option<Self>, Error> {
        let flag = |name: &str| match args.flag(name) {
            None => Ok(None),
            Some(value) => match clean(Some(value)) {
                Some(value) => Ok(Some(value.to_owned())),
                None => Err(Error::from(format!("{name} requires a value."))),
            },
        };
        let [id, secret, scopes] = FLAGS.map(flag);
        let (id, secret, scopes) = (id?, secret?, scopes?);
        let env = |suffix| clean(variable(suffix).1.as_deref()).map(str::to_owned);
        let (id, secret) = if id.is_none() && secret.is_none() && has_key {
            (None, None)
        } else {
            (
                id.or_else(|| env("CLIENT_ID")),
                secret.or_else(|| env("CLIENT_SECRET")),
            )
        };
        let (id, secret) = match (id, secret) {
            (Some(id), Some(secret)) => (id, secret),
            (None, None) if scopes.is_none() => return Ok(None),
            (None, None) if has_key => {
                return Err(format!(
                    "--client-scopes is for an OAuth client, but {}_API_KEY is used.",
                    prefix()
                )
                .into());
            }
            (None, _) => {
                return Err(format!(
                    "an OAuth client needs its ID. Pass --client-id or set {}_CLIENT_ID.",
                    prefix()
                )
                .into());
            }
            (Some(_), None) => {
                return Err(format!(
                    "an OAuth client needs its secret. Set {}_CLIENT_SECRET or pass \
                     --client-secret.",
                    prefix()
                )
                .into());
            }
        };
        let scopes = scopes.or_else(|| env("CLIENT_SCOPES"));
        let mut scopes = oauth::scope_list(scopes.as_deref().unwrap_or(oauth::DEFAULT_SCOPES));
        if scopes.is_empty() {
            return Err("--client-scopes requires at least one scope.".into());
        }
        scopes.sort();
        Ok(Some(Self {
            id,
            secret,
            scopes,
            cache: None,
        }))
    }

    /// An access token for `base`: a cached one that is still valid, or a new
    /// one. `rejected` is a token the server no longer accepts.
    pub(crate) fn access_token(
        &self,
        http: &Http,
        base: &str,
        rejected: Option<&str>,
    ) -> Result<Token, Error> {
        oauth::require_secure(base)?;
        let Some(path) = &self.cache else {
            return Ok(issued(self.request(http, base)?.access_token));
        };
        let usable = |cache: &Cache| {
            cache
                .tokens
                .iter()
                .find(|token| {
                    self.matches(token, base)
                        && token.proof == self.proof(&token.access_token)
                        && oauth::outlasts_renewal(token.expires_at)
                        && rejected != Some(token.access_token.as_str())
                })
                .map(|token| Token {
                    value: token.access_token.clone(),
                    cached: true,
                })
        };
        if let Some(token) = usable(&Cache::load(path)) {
            return Ok(token);
        }
        // Commands that run at once ask for one token together. The lock is for
        // this server, client and scope set alone, so a slow server holds up
        // nobody else. Without it, this command just asks for its own.
        let _turn = config::lock(&self.turn(path, base));
        if let Some(token) = usable(&Cache::load(path)) {
            return Ok(token);
        }
        let token = self.request(http, base)?;
        let value = token.access_token.clone();
        if self.keep(path, base, token).is_err() {
            eprintln!(
                "Note: the access token could not be saved to {}, so the next command asks for \
                 another one.",
                path.display()
            );
        }
        Ok(issued(value))
    }

    /// Adds the token to whatever the file holds by now, in place of the last
    /// one for the same server, client and scopes.
    fn keep(&self, path: &Path, base: &str, token: Cached) -> Result<(), Error> {
        let _lock = config::lock(path)?;
        let mut cache = Cache::load(path);
        cache
            .tokens
            .retain(|old| old.expires_at > oauth::now() && !self.matches(old, base));
        cache.tokens.push(token);
        cache.save(path)
    }

    fn matches(&self, token: &Cached, base: &str) -> bool {
        token.base_url == base && token.client_id == self.id && token.scopes == self.scopes
    }

    /// The token is part of it, because the server knows a secret by its plain
    /// SHA-256: that must not be in a file.
    fn proof(&self, token: &str) -> String {
        digest(&["goodbase-cli-token", token, &self.secret])
    }

    fn turn(&self, path: &Path, base: &str) -> PathBuf {
        let key = digest(&[base, &self.id, &self.scopes.join(" ")]);
        let mut name = path.as_os_str().to_owned();
        name.push(format!(".{}", &key[..16]));
        name.into()
    }

    fn request(&self, http: &Http, base: &str) -> Result<Cached, Error> {
        self.ask(http, base).map_err(|error| self.redact(error))
    }

    fn ask(&self, http: &Http, base: &str) -> Result<Cached, Error> {
        let server = oauth::discover(http, base)?;
        let scope = self.scopes.join(" ");
        let asked_at = oauth::now();
        let reply = http.send(
            &server.token,
            Body::Form(&[
                ("grant_type", "client_credentials"),
                ("client_id", &self.id),
                ("client_secret", &self.secret),
                ("scope", &scope),
                ("resource", &format!("{base}{}", oauth::RESOURCE)),
            ]),
            None,
            None,
        )?;
        if !reply.ok() {
            return Err(match reply.code() {
                Some("invalid_client") => format!(
                    "the server refused the OAuth client {}. Check its ID and secret. The client, \
                     its service account or the account may also be expired, suspended or revoked.",
                    oauth::printable(&self.id)
                )
                .into(),
                Some("invalid_scope") => format!(
                    "the OAuth client may not ask for {}. Name scopes it has with --client-scopes \
                     or {}_CLIENT_SCOPES.",
                    oauth::printable(&scope),
                    prefix()
                )
                .into(),
                Some("rate_limited") => "too many token requests. Try again later.".into(),
                _ => reply.refused("could not get an access token"),
            });
        }
        let tokens = oauth::tokens(&reply, asked_at)?;
        Ok(Cached {
            base_url: base.to_owned(),
            client_id: self.id.clone(),
            scopes: self.scopes.clone(),
            proof: self.proof(&tokens.access),
            access_token: tokens.access,
            expires_at: tokens.expires_at,
        })
    }

    /// Takes the secret out of an error, in case a server sent it back.
    pub(crate) fn redact(&self, error: Error) -> Error {
        match error {
            Error::Message(text) => Error::Message(text.replace(&self.secret, "[redacted]")),
            Error::Usage(text) => Error::Usage(text.replace(&self.secret, "[redacted]")),
        }
    }
}

fn digest(parts: &[&str]) -> String {
    URL_SAFE_NO_PAD.encode(Sha256::digest(parts.join("\0")))
}

fn issued(value: String) -> Token {
    Token {
        value,
        cached: false,
    }
}

impl Cache {
    /// Nothing in the file is worth an error: a token can be asked for again.
    fn load(path: &Path) -> Self {
        let mut cache: Self = fs::read(path)
            .ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())
            .unwrap_or_default();
        cache
            .tokens
            .retain(|token| oauth::visible(&token.access_token));
        cache
    }

    fn save(&self, path: &Path) -> Result<(), Error> {
        let bytes = serde_json::to_vec_pretty(self).map_err(|e| e.to_string())?;
        config::save_private(path, &bytes)
    }
}

pub(crate) struct Refresher {
    pub(crate) client: ServiceClient,
    pub(crate) http: Http,
    pub(crate) base: String,
    pub(crate) current: Arc<StaticTokenProvider>,
}

impl TokenRefresher for Refresher {
    fn refresh<'a>(&'a self) -> BoxFuture<'a, Result<Option<String>, ApiError>> {
        let rejected = self.current.access_token();
        let token = self
            .client
            .access_token(&self.http, &self.base, rejected.as_deref())
            .map(|token| Some(token.value))
            .map_err(|error| {
                // The SDK reports only that the request was unauthorized.
                let (Error::Message(reason) | Error::Usage(reason)) = error;
                eprintln!("Note: could not replace the refused access token: {reason}");
                ApiError::Unauthorized
            });
        Box::pin(std::future::ready(token))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_token_that_cannot_be_a_header_is_not_loaded() {
        let home = tempfile::TempDir::new().unwrap();
        let path = home.path().join("tokens");
        let load = |token: &str| {
            let cached = Cached {
                base_url: "http://127.0.0.1:1".into(),
                client_id: "id".into(),
                scopes: Vec::new(),
                access_token: token.into(),
                expires_at: u64::MAX,
                proof: String::new(),
            };
            let cache = Cache {
                tokens: vec![cached],
            };
            cache.save(&path).unwrap();
            Cache::load(&path).tokens.len()
        };
        assert_eq!(load("service-token-0"), 1);
        assert_eq!(load(""), 0);
        assert_eq!(load("two\r\nlines"), 0);
    }
}

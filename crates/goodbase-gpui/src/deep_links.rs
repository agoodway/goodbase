//! Custom URL scheme (`<scheme>://<account>/<path>`) parser and router.

use std::fmt;
use std::sync::{Arc, Mutex};

use url::Url;

use crate::palette::{OpenBehavior, account_has_access};
use crate::realtime::valid_account_slug;
use crate::shell::{AccountContext, ShellAction};
use crate::{DesktopApp, RegisteredScreen};

/// Parsed external deep link targeting an account and account-relative path.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeepLink {
    pub scheme: String,
    pub account_slug: String,
    pub path: String,
}

impl DeepLink {
    /// Constructs a [`DeepLink`] from a Goodbase web notification URL or path
    /// (such as `https://app.acme.com/dashboard/accounts/acme/projects/42` or
    /// `/accounts/acme/files`).
    pub fn from_web_notification_path(scheme: &str, url_or_path: &str) -> Option<Self> {
        let scheme = scheme.trim().to_ascii_lowercase();
        if scheme.is_empty() {
            return None;
        }
        let (account_slug, path) = parse_web_notification_path(url_or_path)?;
        Some(Self {
            scheme,
            account_slug,
            path,
        })
    }
}

/// Failure modes for parsing or resolving an external deep link.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DeepLinkError {
    InvalidUrl,
    SchemeMismatch,
    MissingAccount,
    InvalidAccountSlug,
    UnmatchedRoute,
    AccessDenied,
}

impl fmt::Display for DeepLinkError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidUrl => write!(f, "invalid deep link URL"),
            Self::SchemeMismatch => write!(f, "deep link scheme does not match this application"),
            Self::MissingAccount => write!(f, "deep link is missing an account slug"),
            Self::InvalidAccountSlug => write!(f, "deep link contains an invalid account slug"),
            Self::UnmatchedRoute => write!(f, "deep link path did not match any registered screen"),
            Self::AccessDenied => write!(f, "current account cannot access the target screen"),
        }
    }
}

impl std::error::Error for DeepLinkError {}

/// Deep link matched against a registered [`DesktopApp`] screen and authorized
/// for the target [`AccountContext`].
///
/// External deep links always open with [`OpenBehavior::Kept`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedDeepLink {
    pub account_slug: String,
    pub route_key: &'static str,
    pub params: serde_json::Value,
    pub open_behavior: OpenBehavior,
}

impl ResolvedDeepLink {
    /// Converts this resolved deep link into a kept [`ShellAction::Open`].
    pub fn to_shell_action(&self) -> ShellAction {
        ShellAction::Open {
            key: self.route_key,
            params: self.params.clone(),
            kept: self.open_behavior == OpenBehavior::Kept,
        }
    }
}

/// Parses an external `<scheme>://<account_slug>/<path>` deep link.
///
/// - Matches `expected_scheme` case-insensitively.
/// - Validates `account_slug` against Goodbase's slug format (`^[a-z0-9]+(-[a-z0-9]+)*$`).
/// - Normalizes `path` with a leading `/`, strips trailing `/` (except `/`),
///   and preserves any query string.
pub fn parse_deep_link(raw: &str, expected_scheme: &str) -> Result<DeepLink, DeepLinkError> {
    if raw.is_empty() || raw.trim() != raw || raw.chars().any(char::is_control) {
        return Err(DeepLinkError::InvalidUrl);
    }
    let expected = expected_scheme.trim();
    if expected.is_empty() {
        return Err(DeepLinkError::InvalidUrl);
    }

    let url = Url::parse(raw).map_err(|_| DeepLinkError::InvalidUrl)?;

    if !url.scheme().eq_ignore_ascii_case(expected) {
        return Err(DeepLinkError::SchemeMismatch);
    }

    if url.cannot_be_a_base()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.port().is_some()
    {
        return Err(DeepLinkError::InvalidUrl);
    }

    let Some(account_slug) = url.host_str().filter(|host| !host.is_empty()) else {
        return Err(DeepLinkError::MissingAccount);
    };

    if !valid_account_slug(account_slug) {
        return Err(DeepLinkError::InvalidAccountSlug);
    }

    let path = normalize_account_path(url.path(), url.query());

    Ok(DeepLink {
        scheme: url.scheme().to_string(),
        account_slug: account_slug.to_string(),
        path,
    })
}

/// Parses Goodbase web notification URLs or relative paths into
/// `(account_slug, normalized_account_path)`.
///
/// Recognizes both `/dashboard/accounts/<slug>(/<path>)` and
/// `/accounts/<slug>(/<path>)`, either as absolute `http(s)` URLs or as
/// root-relative paths.
pub fn parse_web_notification_path(url_or_path: &str) -> Option<(String, String)> {
    let trimmed = url_or_path.trim();
    if trimmed.is_empty() || trimmed.chars().any(char::is_control) || trimmed.contains('\\') {
        return None;
    }

    let parsed = if trimmed.starts_with('/') {
        if trimmed.starts_with("//") {
            return None;
        }
        Url::parse(&format!("https://goodbase.invalid{trimmed}")).ok()?
    } else {
        let url = Url::parse(trimmed).ok()?;
        if !matches!(url.scheme(), "http" | "https") {
            return None;
        }
        url
    };

    let path = parsed.path();
    let rest = path
        .strip_prefix("/dashboard/accounts/")
        .or_else(|| path.strip_prefix("/accounts/"))?;

    let (slug, tail) = rest.split_once('/').unwrap_or((rest, ""));
    if !valid_account_slug(slug) {
        return None;
    }

    let normalized_path = normalize_account_path(tail, parsed.query());
    Some((slug.to_string(), normalized_path))
}

/// Resolves a parsed [`DeepLink`] against registered screens in `app` and checks
/// `permission` and `scope` gates on `account`.
///
/// Always returns [`OpenBehavior::Kept`] so external links are never overwritten
/// by subsequent preview navigation.
pub fn resolve_deep_link(
    link: &DeepLink,
    app: &DesktopApp,
    account: &AccountContext,
) -> Result<ResolvedDeepLink, DeepLinkError> {
    if account.account().slug != link.account_slug {
        return Err(DeepLinkError::AccessDenied);
    }

    let matched = match_screen(app, &link.path).or_else(|| {
        link.path
            .split_once('?')
            .and_then(|(path_only, _)| match_screen(app, path_only))
    });

    let Some((screen, params)) = matched else {
        return Err(DeepLinkError::UnmatchedRoute);
    };

    if !account_has_access(
        account,
        screen.permission.as_deref(),
        screen.scope.as_deref(),
    ) {
        return Err(DeepLinkError::AccessDenied);
    }

    Ok(ResolvedDeepLink {
        account_slug: link.account_slug.clone(),
        route_key: screen.key,
        params,
        open_behavior: OpenBehavior::Kept,
    })
}

fn match_screen<'a>(
    app: &'a DesktopApp,
    path: &str,
) -> Option<(&'a RegisteredScreen, serde_json::Value)> {
    app.screens()
        .values()
        .find_map(|screen| (screen.path_matcher)(path).map(|params| (screen, params)))
}

fn normalize_account_path(raw_path: &str, query: Option<&str>) -> String {
    let trimmed = raw_path.trim_end_matches('/');
    let mut normalized = if trimmed.is_empty() {
        "/".to_string()
    } else if trimmed.starts_with('/') {
        trimmed.to_string()
    } else {
        format!("/{trimmed}")
    };

    if let Some(query) = query.filter(|q| !q.is_empty()) {
        normalized.push('?');
        normalized.push_str(query);
    }

    normalized
}

/// Stores the latest external [`DeepLink`] arriving before sign-in or onboarding
/// finishes so it takes priority over session restoration once the app is ready.
///
/// Cloning shares the same underlying pending slot.
#[derive(Debug, Clone, Default)]
pub struct PendingDeepLinkQueue {
    pending: Arc<Mutex<Option<DeepLink>>>,
}

impl PendingDeepLinkQueue {
    /// Creates an empty pending deep-link queue.
    pub fn new() -> Self {
        Self::default()
    }

    /// Stores `link` as the pending deep link. If an earlier link was queued,
    /// the latest link wins.
    pub fn enqueue(&self, link: DeepLink) {
        *self.pending.lock().expect("pending deep link lock") = Some(link);
    }

    /// Parses `raw` against `expected_scheme` and queues it on success.
    pub fn enqueue_raw(&self, raw: &str, expected_scheme: &str) -> Result<DeepLink, DeepLinkError> {
        let link = parse_deep_link(raw, expected_scheme)?;
        self.enqueue(link.clone());
        Ok(link)
    }

    /// Returns a clone of the currently pending deep link without consuming it.
    pub fn peek(&self) -> Option<DeepLink> {
        self.pending.lock().expect("pending deep link lock").clone()
    }

    /// Returns `true` when a pending deep link is waiting to preempt startup restoration.
    pub fn has_pending(&self) -> bool {
        self.pending
            .lock()
            .expect("pending deep link lock")
            .is_some()
    }

    /// Consumes and returns the pending deep link once sign-in and onboarding finish.
    pub fn take_pending(&self) -> Option<DeepLink> {
        self.pending.lock().expect("pending deep link lock").take()
    }

    /// Clears any queued deep link.
    pub fn clear(&self) {
        *self.pending.lock().expect("pending deep link lock") = None;
    }
}

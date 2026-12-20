//! Atomic local preferences and Workspace layout snapshot storage.

use std::collections::BTreeMap;
use std::fmt::{self, Write as _};
use std::fs::{self, OpenOptions};
use std::io::{self, Write as _};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

/// Current on-disk schema version for [`WorkspaceSnapshot`].
pub const WORKSPACE_SNAPSHOT_VERSION: u32 = 1;

static ATOMIC_WRITE_COUNTER: AtomicU64 = AtomicU64::new(0);

/// Errors returned by local filesystem storage operations.
#[derive(Debug)]
pub enum StorageError {
    Io(io::Error),
    Serialize(serde_json::Error),
    UnavailableBaseDir(&'static str),
}

impl fmt::Display for StorageError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io(err) => write!(f, "storage I/O error: {err}"),
            Self::Serialize(err) => write!(f, "storage JSON serialization error: {err}"),
            Self::UnavailableBaseDir(kind) => {
                write!(
                    f,
                    "OS {kind} directory is not available in this environment"
                )
            }
        }
    }
}

impl std::error::Error for StorageError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Io(err) => Some(err),
            Self::Serialize(err) => Some(err),
            Self::UnavailableBaseDir(_) => None,
        }
    }
}

impl From<io::Error> for StorageError {
    fn from(err: io::Error) -> Self {
        Self::Io(err)
    }
}

impl From<serde_json::Error> for StorageError {
    fn from(err: serde_json::Error) -> Self {
        Self::Serialize(err)
    }
}

/// Encodes an arbitrary string into a single filesystem-safe, collision-resistant
/// path segment containing only `[a-z0-9-]`.
///
/// Prevents path traversal (`..`, `/`, `\`), Windows reserved characters (`:`),
/// and unbounded path lengths while preserving a short human-readable prefix.
pub fn encode_fs_key(value: &str) -> String {
    let prefix = sanitized_prefix(value, 24);
    let hash = sha256_hex_prefix(value.as_bytes());
    if prefix.is_empty() {
        format!("k--{hash}")
    } else {
        format!("{prefix}--{hash}")
    }
}

/// Encodes `(server_origin, user_id, account_slug)` into a single filesystem-safe,
/// collision-free path segment.
pub fn encode_account_scope_key(server_origin: &str, user_id: &str, account_slug: &str) -> String {
    let normalized_origin = server_origin.trim_end_matches('/');
    let mut hasher = Sha256::new();
    hash_length_prefixed(&mut hasher, normalized_origin.as_bytes());
    hash_length_prefixed(&mut hasher, user_id.as_bytes());
    hash_length_prefixed(&mut hasher, account_slug.as_bytes());
    let digest = hasher.finalize();
    let hash = hex_encode(&digest[..16]);

    let prefix = sanitized_prefix(account_slug, 24);
    if prefix.is_empty() {
        format!("acct--{hash}")
    } else {
        format!("{prefix}--{hash}")
    }
}

fn hash_length_prefixed(hasher: &mut Sha256, bytes: &[u8]) {
    hasher.update((bytes.len() as u64).to_be_bytes());
    hasher.update(bytes);
}

fn sha256_hex_prefix(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    hex_encode(&digest[..16])
}

fn hex_encode(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        let _ = write!(&mut out, "{byte:02x}");
    }
    out
}

fn sanitized_prefix(value: &str, max_len: usize) -> String {
    let mut out = String::new();
    let mut prev_dash = false;

    for ch in value.chars() {
        if out.len() >= max_len {
            break;
        }
        if ch.is_ascii_alphanumeric() {
            out.push(ch.to_ascii_lowercase());
            prev_dash = false;
        } else if !out.is_empty() && !prev_dash {
            out.push('-');
            prev_dash = true;
        }
    }

    while out.ends_with('-') {
        out.pop();
    }

    out
}

fn safe_app_dir_name(app_id: &str) -> String {
    let is_clean = !app_id.is_empty()
        && app_id.len() <= 128
        && !app_id.starts_with('.')
        && !app_id.ends_with('.')
        && !app_id.contains("..")
        && app_id
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.'));

    if is_clean {
        app_id.to_string()
    } else {
        encode_fs_key(app_id)
    }
}

/// Platform directory layout for local Goodbase desktop config and state files.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StoragePaths {
    config_dir: PathBuf,
    data_dir: PathBuf,
}

impl StoragePaths {
    /// Resolves OS-standard config (`dirs::config_dir`) and local data
    /// (`dirs::data_local_dir`) directories for `app_id`.
    pub fn for_app(app_id: &str) -> Result<Self, StorageError> {
        let safe_id = safe_app_dir_name(app_id);
        let config_base = dirs::config_dir().ok_or(StorageError::UnavailableBaseDir("config"))?;
        let data_base =
            dirs::data_local_dir().ok_or(StorageError::UnavailableBaseDir("local data"))?;

        Ok(Self {
            config_dir: config_base.join(&safe_id),
            data_dir: data_base.join(safe_id),
        })
    }

    /// Creates an isolated directory layout rooted inside `dir` (ideal for tests).
    pub fn in_dir(dir: impl AsRef<Path>) -> Self {
        let root = dir.as_ref();
        Self {
            config_dir: root.join("config"),
            data_dir: root.join("data"),
        }
    }

    pub fn config_dir(&self) -> &Path {
        &self.config_dir
    }

    pub fn data_dir(&self) -> &Path {
        &self.data_dir
    }

    pub fn app_preferences_path(&self) -> PathBuf {
        self.config_dir.join("app_preferences.json")
    }

    pub fn account_preferences_path(
        &self,
        server_origin: &str,
        user_id: &str,
        account_slug: &str,
    ) -> PathBuf {
        let key = encode_account_scope_key(server_origin, user_id, account_slug);
        self.config_dir.join("accounts").join(format!("{key}.json"))
    }

    pub fn workspace_snapshot_path(
        &self,
        server_origin: &str,
        user_id: &str,
        account_slug: &str,
    ) -> PathBuf {
        let key = encode_account_scope_key(server_origin, user_id, account_slug);
        self.data_dir.join("snapshots").join(format!("{key}.json"))
    }

    pub fn last_active_session_path(&self) -> PathBuf {
        self.data_dir.join("last_active_session.json")
    }
}

/// Atomically writes `value` as pretty-printed JSON to `path`.
///
/// Writes to `<file>.tmp.<pid>.<counter>` in the same directory, flushes and syncs
/// the file descriptor, and renames it into place so crashes never leave half-written JSON.
pub fn write_json_atomic<T: Serialize>(path: &Path, value: &T) -> Result<(), StorageError> {
    let file_name = path.file_name().ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            "atomic write path must have a file name",
        )
    })?;

    let parent = path.parent().filter(|p| !p.as_os_str().is_empty());
    if let Some(parent_dir) = parent {
        fs::create_dir_all(parent_dir)?;
    }

    let bytes = serde_json::to_vec_pretty(value)?;

    let pid = std::process::id();
    let counter = ATOMIC_WRITE_COUNTER.fetch_add(1, Ordering::Relaxed);
    let mut tmp_name = file_name.to_os_string();
    tmp_name.push(format!(".tmp.{pid}.{counter}"));
    let tmp_path = match parent {
        Some(parent_dir) => parent_dir.join(tmp_name),
        None => PathBuf::from(tmp_name),
    };

    let write_result = (|| -> io::Result<()> {
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&tmp_path)?;
        file.write_all(&bytes)?;
        file.flush()?;
        file.sync_all()?;
        Ok(())
    })();

    if let Err(err) = write_result {
        let _ = fs::remove_file(&tmp_path);
        return Err(StorageError::Io(err));
    }

    if let Err(err) = fs::rename(&tmp_path, path) {
        let _ = fs::remove_file(&tmp_path);
        return Err(StorageError::Io(err));
    }

    Ok(())
}

/// Loads a JSON file from `path`, returning `None` if the file is missing,
/// unreadable, or contains malformed JSON.
pub fn load_json_optional<T: DeserializeOwned>(path: &Path) -> Option<T> {
    let bytes = fs::read(path).ok()?;
    serde_json::from_slice(&bytes).ok()
}

/// Loads a JSON file from `path`, returning `T::default()` if the file is missing,
/// unreadable, or contains malformed JSON. Never panics or blocks launch.
pub fn load_json_or_default<T: DeserializeOwned + Default>(path: &Path) -> T {
    load_json_optional(path).unwrap_or_default()
}

type ChangeCallback = Arc<dyn Fn(&str, u64) + Send + Sync>;

struct PreferenceStore {
    backing_path: Option<PathBuf>,
    values: Mutex<BTreeMap<String, serde_json::Value>>,
    version: AtomicU64,
    next_listener_id: AtomicU64,
    listeners: Mutex<BTreeMap<u64, ChangeCallback>>,
}

impl PreferenceStore {
    fn in_memory() -> Self {
        Self {
            backing_path: None,
            values: Mutex::new(BTreeMap::new()),
            version: AtomicU64::new(0),
            next_listener_id: AtomicU64::new(1),
            listeners: Mutex::new(BTreeMap::new()),
        }
    }

    fn open(path: PathBuf) -> Self {
        let initial: BTreeMap<String, serde_json::Value> = load_json_or_default(&path);
        Self {
            backing_path: Some(path),
            values: Mutex::new(initial),
            version: AtomicU64::new(0),
            next_listener_id: AtomicU64::new(1),
            listeners: Mutex::new(BTreeMap::new()),
        }
    }

    fn path(&self) -> Option<&Path> {
        self.backing_path.as_deref()
    }

    fn get<T: DeserializeOwned>(&self, key: &str) -> Result<Option<T>, serde_json::Error> {
        let guard = self.values.lock().unwrap_or_else(|e| e.into_inner());
        match guard.get(key) {
            Some(value) => serde_json::from_value(value.clone()).map(Some),
            None => Ok(None),
        }
    }

    fn set<T: Serialize>(&self, key: impl Into<String>, value: T) -> Result<(), serde_json::Error> {
        let key = key.into();
        let json = serde_json::to_value(value)?;
        let new_version = {
            let mut guard = self.values.lock().unwrap_or_else(|e| e.into_inner());
            guard.insert(key.clone(), json);
            let version = self.version.fetch_add(1, Ordering::AcqRel) + 1;
            if let Some(path) = self.backing_path.as_deref() {
                let _ = write_json_atomic(path, &*guard);
            }
            version
        };
        self.notify_listeners(&key, new_version);
        Ok(())
    }

    fn remove(&self, key: &str) -> bool {
        let removed_version = {
            let mut guard = self.values.lock().unwrap_or_else(|e| e.into_inner());
            if guard.remove(key).is_some() {
                let version = self.version.fetch_add(1, Ordering::AcqRel) + 1;
                if let Some(path) = self.backing_path.as_deref() {
                    let _ = write_json_atomic(path, &*guard);
                }
                Some(version)
            } else {
                None
            }
        };

        if let Some(version) = removed_version {
            self.notify_listeners(key, version);
            true
        } else {
            false
        }
    }

    fn flush(&self) -> Result<(), StorageError> {
        let Some(path) = self.backing_path.as_deref() else {
            return Ok(());
        };
        let guard = self.values.lock().unwrap_or_else(|e| e.into_inner());
        write_json_atomic(path, &*guard)
    }

    fn version(&self) -> u64 {
        self.version.load(Ordering::Acquire)
    }

    fn subscribe<F>(&self, callback: F) -> u64
    where
        F: Fn(&str, u64) + Send + Sync + 'static,
    {
        let id = self.next_listener_id.fetch_add(1, Ordering::Relaxed);
        self.listeners
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(id, Arc::new(callback));
        id
    }

    fn unsubscribe(&self, subscription_id: u64) -> bool {
        self.listeners
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&subscription_id)
            .is_some()
    }

    fn notify_listeners(&self, key: &str, version: u64) {
        let callbacks: Vec<ChangeCallback> = self
            .listeners
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .values()
            .cloned()
            .collect();
        for callback in callbacks {
            callback(key, version);
        }
    }
}

/// Local preferences scoped to `(server, user, account, device)`.
#[derive(Clone)]
pub struct AccountPreferences {
    inner: Arc<PreferenceStore>,
}

impl Default for AccountPreferences {
    fn default() -> Self {
        Self::new()
    }
}

impl fmt::Debug for AccountPreferences {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("AccountPreferences")
            .field("path", &self.inner.backing_path)
            .field("version", &self.version())
            .finish()
    }
}

impl AccountPreferences {
    /// Creates an in-memory preference store (for tests and ephemeral contexts).
    pub fn new() -> Self {
        Self {
            inner: Arc::new(PreferenceStore::in_memory()),
        }
    }

    /// Opens a JSON-backed preference store at `path`.
    ///
    /// Missing or corrupt files gracefully fall back to an empty map.
    pub fn open(path: impl Into<PathBuf>) -> Self {
        Self {
            inner: Arc::new(PreferenceStore::open(path.into())),
        }
    }

    /// Returns the backing JSON file path, if persisted to disk.
    pub fn path(&self) -> Option<&Path> {
        self.inner.path()
    }

    pub fn get<T: DeserializeOwned>(&self, key: &str) -> Result<Option<T>, serde_json::Error> {
        self.inner.get(key)
    }

    pub fn set<T: Serialize>(
        &self,
        key: impl Into<String>,
        value: T,
    ) -> Result<(), serde_json::Error> {
        self.inner.set(key, value)
    }

    /// Removes `key` if present, persisting the updated map and notifying subscribers.
    pub fn remove(&self, key: &str) -> bool {
        self.inner.remove(key)
    }

    /// Explicitly flushes the preference map to its backing file, returning any I/O error.
    pub fn flush(&self) -> Result<(), StorageError> {
        self.inner.flush()
    }

    /// Monotonically increasing change counter for reactive GPUI window updates.
    pub fn version(&self) -> u64 {
        self.inner.version()
    }

    /// Registers a change listener invoked with `(changed_key, new_version)` after every mutation.
    pub fn subscribe<F>(&self, callback: F) -> u64
    where
        F: Fn(&str, u64) + Send + Sync + 'static,
    {
        self.inner.subscribe(callback)
    }

    /// Removes a previously registered change listener by subscription ID.
    pub fn unsubscribe(&self, subscription_id: u64) -> bool {
        self.inner.unsubscribe(subscription_id)
    }
}

/// Device-local application-wide preferences (theme, configurable server URL).
#[derive(Clone)]
pub struct AppPreferences {
    inner: Arc<PreferenceStore>,
}

impl Default for AppPreferences {
    fn default() -> Self {
        Self::new()
    }
}

impl fmt::Debug for AppPreferences {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("AppPreferences")
            .field("path", &self.inner.backing_path)
            .field("version", &self.version())
            .finish()
    }
}

impl AppPreferences {
    /// Creates an in-memory preference store (for tests and ephemeral contexts).
    pub fn new() -> Self {
        Self {
            inner: Arc::new(PreferenceStore::in_memory()),
        }
    }

    /// Opens a JSON-backed preference store at `path`.
    ///
    /// Missing or corrupt files gracefully fall back to an empty map.
    pub fn open(path: impl Into<PathBuf>) -> Self {
        Self {
            inner: Arc::new(PreferenceStore::open(path.into())),
        }
    }

    /// Returns the backing JSON file path, if persisted to disk.
    pub fn path(&self) -> Option<&Path> {
        self.inner.path()
    }

    pub fn get<T: DeserializeOwned>(&self, key: &str) -> Result<Option<T>, serde_json::Error> {
        self.inner.get(key)
    }

    pub fn set<T: Serialize>(
        &self,
        key: impl Into<String>,
        value: T,
    ) -> Result<(), serde_json::Error> {
        self.inner.set(key, value)
    }

    /// Removes `key` if present, persisting the updated map and notifying subscribers.
    pub fn remove(&self, key: &str) -> bool {
        self.inner.remove(key)
    }

    /// Explicitly flushes the preference map to its backing file, returning any I/O error.
    pub fn flush(&self) -> Result<(), StorageError> {
        self.inner.flush()
    }

    /// Monotonically increasing change counter for reactive GPUI window updates.
    pub fn version(&self) -> u64 {
        self.inner.version()
    }

    /// Registers a change listener invoked with `(changed_key, new_version)` after every mutation.
    pub fn subscribe<F>(&self, callback: F) -> u64
    where
        F: Fn(&str, u64) + Send + Sync + 'static,
    {
        self.inner.subscribe(callback)
    }

    /// Removes a previously registered change listener by subscription ID.
    pub fn unsubscribe(&self, subscription_id: u64) -> bool {
        self.inner.unsubscribe(subscription_id)
    }
}

/// Serializable Workspace layout snapshot saved per `(server, user, account, device)`.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct WorkspaceSnapshot {
    pub version: u32,
    pub kept_tabs: Vec<SavedTab>,
}

impl WorkspaceSnapshot {
    /// Creates a [`WorkspaceSnapshot`] tagged with [`WORKSPACE_SNAPSHOT_VERSION`].
    pub fn new(kept_tabs: Vec<SavedTab>) -> Self {
        Self {
            version: WORKSPACE_SNAPSHOT_VERSION,
            kept_tabs,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SavedTab {
    pub route_key: String,
    pub params: serde_json::Value,
}

/// Identifies the most recently active account window on this device.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LastActiveSession {
    pub server_origin: String,
    pub user_id: String,
    pub account_slug: String,
}

/// Atomic disk store for [`WorkspaceSnapshot`]s and [`LastActiveSession`].
#[derive(Debug, Clone)]
pub struct SnapshotStore {
    paths: StoragePaths,
}

impl SnapshotStore {
    pub fn new(paths: StoragePaths) -> Self {
        Self { paths }
    }

    pub fn paths(&self) -> &StoragePaths {
        &self.paths
    }

    /// Atomically saves a [`WorkspaceSnapshot`] scoped to `(server_origin, user_id, account_slug)`.
    ///
    /// If `snapshot.version == 0`, it is stamped with [`WORKSPACE_SNAPSHOT_VERSION`].
    pub fn save_workspace_snapshot(
        &self,
        server_origin: &str,
        user_id: &str,
        account_slug: &str,
        snapshot: &WorkspaceSnapshot,
    ) -> Result<(), StorageError> {
        let path = self
            .paths
            .workspace_snapshot_path(server_origin, user_id, account_slug);
        if snapshot.version == 0 {
            let versioned = WorkspaceSnapshot {
                version: WORKSPACE_SNAPSHOT_VERSION,
                kept_tabs: snapshot.kept_tabs.clone(),
            };
            write_json_atomic(&path, &versioned)
        } else {
            write_json_atomic(&path, snapshot)
        }
    }

    /// Loads a [`WorkspaceSnapshot`] for `(server_origin, user_id, account_slug)`.
    ///
    /// Returns `None` if missing, corrupt JSON, or if the snapshot's `version`
    /// does not match [`WORKSPACE_SNAPSHOT_VERSION`].
    pub fn load_workspace_snapshot(
        &self,
        server_origin: &str,
        user_id: &str,
        account_slug: &str,
    ) -> Option<WorkspaceSnapshot> {
        let path = self
            .paths
            .workspace_snapshot_path(server_origin, user_id, account_slug);
        let snapshot: WorkspaceSnapshot = load_json_optional(&path)?;
        if snapshot.version != WORKSPACE_SNAPSHOT_VERSION {
            return None;
        }
        Some(snapshot)
    }

    /// Removes the saved [`WorkspaceSnapshot`] for `(server_origin, user_id, account_slug)`.
    pub fn delete_workspace_snapshot(
        &self,
        server_origin: &str,
        user_id: &str,
        account_slug: &str,
    ) -> Result<(), StorageError> {
        let path = self
            .paths
            .workspace_snapshot_path(server_origin, user_id, account_slug);
        match fs::remove_file(path) {
            Ok(()) => Ok(()),
            Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(()),
            Err(err) => Err(StorageError::Io(err)),
        }
    }

    /// Atomically saves the last active session on this device.
    pub fn save_last_active_session(
        &self,
        session: &LastActiveSession,
    ) -> Result<(), StorageError> {
        write_json_atomic(&self.paths.last_active_session_path(), session)
    }

    /// Loads the last active session, returning `None` if missing, corrupt, or incomplete.
    pub fn load_last_active_session(&self) -> Option<LastActiveSession> {
        let session: LastActiveSession =
            load_json_optional(&self.paths.last_active_session_path())?;
        if session.server_origin.is_empty()
            || session.user_id.is_empty()
            || session.account_slug.is_empty()
        {
            return None;
        }
        Some(session)
    }

    /// Clears the saved last active session file.
    pub fn clear_last_active_session(&self) -> Result<(), StorageError> {
        match fs::remove_file(self.paths.last_active_session_path()) {
            Ok(()) => Ok(()),
            Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(()),
            Err(err) => Err(StorageError::Io(err)),
        }
    }
}

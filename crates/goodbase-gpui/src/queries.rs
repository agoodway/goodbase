//! Reactive online-first GPUI query cache and realtime invalidation coordinator.
//!
//! Each active query key is backed by a single shared GPUI `Entity<QueryState<Q::Output>>`
//! so multiple views watching the same [`Query`] share one in-flight fetch and
//! automatically re-render on state transitions.

use std::any::{Any, TypeId};
use std::collections::hash_map::DefaultHasher;
use std::collections::{HashMap, HashSet, VecDeque};
use std::hash::{Hash, Hasher};
use std::marker::PhantomData;
use std::sync::{Arc, Mutex, Weak};
use std::time::{Duration, Instant};

use goodbase_client::{AccountClient, ApiError, BoxFuture};
use gpui_kit::{AnyEntity, App, AppContext as _, AsyncApp, Context, Entity, Subscription};
use tokio::sync::mpsc;

use crate::realtime::{AccountRealtime, InvalidationEvent, RealtimeSubscription};

/// Default stale window matching Goodbase's `@agoodway/goodbase-react` query defaults (30s).
pub const DEFAULT_STALE_TIME: Duration = Duration::from_secs(30);

/// Default invalidation batch window matching `packages/react/src/use_realtime_invalidation.ts` (100ms).
pub const DEFAULT_INVALIDATION_BATCH_WINDOW: Duration = Duration::from_millis(100);

/// Maximum number of idle (zero-watcher) cached query entries retained before oldest-first eviction.
pub const MAX_IDLE_CACHE_ENTRIES: usize = 128;

/// Maximum number of invalidated resource names retained in history.
pub const MAX_INVALIDATED_HISTORY: usize = 256;

/// Fetch lifecycle state for a cached query.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum FetchStatus {
    #[default]
    Idle,
    Loading,
    Refreshing,
}

/// Snapshot of a reactive query's cached data and status.
#[derive(Debug)]
pub struct QueryState<T> {
    pub data: Option<Arc<T>>,
    pub status: FetchStatus,
    pub error: Option<Arc<ApiError>>,
    pub updated_at: Option<Instant>,
}

impl<T> Default for QueryState<T> {
    fn default() -> Self {
        Self {
            data: None,
            status: FetchStatus::Idle,
            error: None,
            updated_at: None,
        }
    }
}

impl<T> Clone for QueryState<T> {
    fn clone(&self) -> Self {
        Self {
            data: self.data.clone(),
            status: self.status,
            error: self.error.clone(),
            updated_at: self.updated_at,
        }
    }
}

/// Typed, account-scoped read query.
pub trait Query: Clone + Eq + Hash + Send + Sync + 'static {
    type Output: Send + Sync + 'static;

    /// Optional Goodbase invalidation resource name (`app:changes:<account_slug>:<resource>`).
    const RESOURCE: Option<&'static str> = None;

    fn fetch<'a>(
        &'a self,
        client: &'a AccountClient,
    ) -> BoxFuture<'a, Result<Self::Output, ApiError>>;
}

/// Returns whether a failed fetch attempt should be retried under Goodbase's query defaults.
///
/// Never retries `401` (`Unauthorized`), `403` (`Forbidden`), `404` (`NotFound`), or client
/// validation/decode errors; retries transient transport and 5xx/408/429 errors at most once.
pub fn should_retry_error(attempt: usize, error: &ApiError) -> bool {
    if attempt >= 1 {
        return false;
    }
    match error {
        ApiError::Unauthorized
        | ApiError::Forbidden(_)
        | ApiError::NotFound(_)
        | ApiError::Validation(_)
        | ApiError::Decode(_)
        | ApiError::InvalidConfig(_) => false,
        ApiError::Http { status, .. } => matches!(*status, 408 | 429 | 500..=599),
        ApiError::Transport(_) => true,
    }
}

trait DynKey: Send + Sync + 'static {
    fn hash_value(&self) -> u64;
    fn eq_any(&self, other: &dyn Any) -> bool;
    fn as_any(&self) -> &dyn Any;
}

struct TypedKey<Q>(Q);

impl<Q: Eq + Hash + Send + Sync + 'static> DynKey for TypedKey<Q> {
    fn hash_value(&self) -> u64 {
        let mut hasher = DefaultHasher::new();
        TypeId::of::<Q>().hash(&mut hasher);
        self.0.hash(&mut hasher);
        hasher.finish()
    }

    fn eq_any(&self, other: &dyn Any) -> bool {
        other
            .downcast_ref::<Q>()
            .is_some_and(|other_q| self.0 == *other_q)
    }

    fn as_any(&self) -> &dyn Any {
        &self.0
    }
}

#[derive(Clone)]
struct CacheKey(Arc<dyn DynKey>);

impl CacheKey {
    fn new<Q: Eq + Hash + Send + Sync + 'static>(query: Q) -> Self {
        Self(Arc::new(TypedKey(query)))
    }
}

impl PartialEq for CacheKey {
    fn eq(&self, other: &Self) -> bool {
        self.0.type_id() == other.0.type_id() && self.0.eq_any(other.0.as_any())
    }
}

impl Eq for CacheKey {}

impl Hash for CacheKey {
    fn hash<H: Hasher>(&self, state: &mut H) {
        self.0.hash_value().hash(state);
    }
}

type RefetchFn =
    Arc<dyn Fn(QueryClient, CacheKey, AccountClient, u64, &mut AsyncApp) + Send + Sync>;
type PurgeFn = Arc<dyn Fn(&AnyEntity, &mut App) + Send + Sync>;

struct CacheEntry {
    entity: AnyEntity,
    client: AccountClient,
    refetch_fn: RefetchFn,
    purge_fn: PurgeFn,
    resource: Option<&'static str>,
    in_flight: bool,
    generation: u64,
    updated_at: Option<Instant>,
    invalidated: bool,
    watchers: usize,
    last_accessed_seq: u64,
}

enum CacheCommand {
    ScheduleBatch,
    PurgeEntities(Vec<(AnyEntity, PurgeFn)>),
}

struct CacheStore {
    entries: HashMap<CacheKey, CacheEntry>,
    resource_index: HashMap<String, HashSet<CacheKey>>,
    dirty_keys: HashSet<CacheKey>,
    trailing_keys: HashSet<CacheKey>,
    batch_timer_scheduled: bool,
    command_tx: Option<mpsc::UnboundedSender<CacheCommand>>,
    next_access_seq: u64,
}

impl CacheStore {
    fn new() -> Self {
        Self {
            entries: HashMap::new(),
            resource_index: HashMap::new(),
            dirty_keys: HashSet::new(),
            trailing_keys: HashSet::new(),
            batch_timer_scheduled: false,
            command_tx: None,
            next_access_seq: 0,
        }
    }

    fn next_seq(&mut self) -> u64 {
        self.next_access_seq = self.next_access_seq.wrapping_add(1);
        self.next_access_seq
    }

    fn evict_idle_entries_if_needed(&mut self, max_idle_entries: usize) {
        let mut idle: Vec<(u64, CacheKey)> = self
            .entries
            .iter()
            .filter(|(_, entry)| entry.watchers == 0)
            .map(|(key, entry)| (entry.last_accessed_seq, key.clone()))
            .collect();

        if idle.len() <= max_idle_entries {
            return;
        }

        let excess = idle.len() - max_idle_entries;
        idle.sort_unstable_by_key(|(seq, _)| *seq);

        for (_, key) in idle.into_iter().take(excess) {
            self.remove_entry(&key);
        }
    }

    fn remove_entry(&mut self, key: &CacheKey) {
        self.dirty_keys.remove(key);
        self.trailing_keys.remove(key);
        if let Some(entry) = self.entries.remove(key)
            && let Some(resource) = entry.resource
            && let Some(set) = self.resource_index.get_mut(resource)
        {
            set.remove(key);
            if set.is_empty() {
                self.resource_index.remove(resource);
            }
        }
    }
}

struct QueryClientInner {
    default_client: Option<AccountClient>,
    stale_time: Duration,
    batch_window: Duration,
    retry_delay: Duration,
    state: Mutex<CacheStore>,
    invalidated_resources: Mutex<VecDeque<String>>,
}

struct WatcherGuard {
    inner: Weak<QueryClientInner>,
    key: CacheKey,
}

impl Drop for WatcherGuard {
    fn drop(&mut self) {
        if let Some(inner) = self.inner.upgrade() {
            let mut store = inner.state.lock().unwrap_or_else(|e| e.into_inner());
            if store.entries.contains_key(&self.key) {
                let seq = store.next_seq();
                if let Some(entry) = store.entries.get_mut(&self.key) {
                    entry.watchers = entry.watchers.saturating_sub(1);
                    entry.last_accessed_seq = seq;
                }
                store.evict_idle_entries_if_needed(MAX_IDLE_CACHE_ENTRIES);
            }
        }
    }
}

/// Subscription handle returned when a view watches a [`Query`].
///
/// Holds the GPUI observer [`Subscription`] so the owning view re-renders automatically
/// on query state changes and cleans up the observation when dropped.
pub struct QueryHandle<Q: Query> {
    state: QueryState<Q::Output>,
    entity: Option<Entity<QueryState<Q::Output>>>,
    _subscription: Option<Subscription>,
    _watcher_guard: Option<WatcherGuard>,
    _marker: PhantomData<Q>,
}

impl<Q: Query> QueryHandle<Q> {
    /// Creates a detached pending handle (Phase 0 compatible).
    pub fn pending() -> Self {
        Self {
            state: QueryState {
                status: FetchStatus::Loading,
                ..QueryState::default()
            },
            entity: None,
            _subscription: None,
            _watcher_guard: None,
            _marker: PhantomData,
        }
    }

    /// Returns the initial fallback state snapshot (Phase 0 compatible).
    ///
    /// For live reactive state backed by GPUI entities, prefer [`QueryHandle::read`].
    pub fn state(&self) -> &QueryState<Q::Output> {
        &self.state
    }

    /// Reads the live [`QueryState`] from the shared GPUI [`Entity`].
    pub fn read<'a>(&'a self, cx: &'a App) -> &'a QueryState<Q::Output> {
        match &self.entity {
            Some(entity) => entity.read(cx),
            None => &self.state,
        }
    }

    /// Returns the shared GPUI [`Entity`] backing this handle, if attached to a [`QueryClient`].
    pub fn entity(&self) -> Option<&Entity<QueryState<Q::Output>>> {
        self.entity.as_ref()
    }
}

/// Account-scoped reactive query cache and invalidation coordinator.
#[derive(Clone)]
pub struct QueryClient {
    inner: Arc<QueryClientInner>,
}

impl Default for QueryClient {
    fn default() -> Self {
        Self::new()
    }
}

impl QueryClient {
    /// Creates a new [`QueryClient`] with Goodbase defaults (`30s` stale time, `100ms` invalidation batching).
    pub fn new() -> Self {
        Self::with_options(
            None,
            DEFAULT_STALE_TIME,
            DEFAULT_INVALIDATION_BATCH_WINDOW,
            Duration::ZERO,
        )
    }

    /// Creates a new [`QueryClient`] bound to a default [`AccountClient`] for use with [`QueryClient::watch_bound`].
    pub fn with_client(client: AccountClient) -> Self {
        Self::with_options(
            Some(client),
            DEFAULT_STALE_TIME,
            DEFAULT_INVALIDATION_BATCH_WINDOW,
            Duration::ZERO,
        )
    }

    /// Creates a [`QueryClient`] with custom stale window, invalidation batch window, and retry delay.
    pub fn with_options(
        default_client: Option<AccountClient>,
        stale_time: Duration,
        batch_window: Duration,
        retry_delay: Duration,
    ) -> Self {
        Self {
            inner: Arc::new(QueryClientInner {
                default_client,
                stale_time,
                batch_window,
                retry_delay,
                state: Mutex::new(CacheStore::new()),
                invalidated_resources: Mutex::new(VecDeque::new()),
            }),
        }
    }

    pub fn default_client(&self) -> Option<&AccountClient> {
        self.inner.default_client.as_ref()
    }

    pub fn stale_time(&self) -> Duration {
        self.inner.stale_time
    }

    pub fn batch_window(&self) -> Duration {
        self.inner.batch_window
    }

    /// Watches a [`Query`] from a GPUI view, sharing one `Entity<QueryState<Q::Output>>`
    /// and deduplicating concurrent in-flight fetches across all views watching the same key.
    ///
    /// Automatically registers `cx.observe(&entity, |_, _, cx| cx.notify())` and unsubscribes
    /// cleanly when the returned [`QueryHandle`] is dropped.
    pub fn watch<Q, V>(
        &self,
        query: Q,
        client: AccountClient,
        cx: &mut Context<V>,
    ) -> QueryHandle<Q>
    where
        Q: Query,
        V: 'static,
    {
        let key = CacheKey::new(query.clone());
        let entity = self.get_or_start_query(query, key.clone(), client, cx);
        let subscription = cx.observe(&entity, |_, _, cx| cx.notify());
        let initial_state = entity.read(cx).clone();

        QueryHandle {
            state: initial_state,
            entity: Some(entity),
            _subscription: Some(subscription),
            _watcher_guard: Some(WatcherGuard {
                inner: Arc::downgrade(&self.inner),
                key,
            }),
            _marker: PhantomData,
        }
    }

    /// Watches a [`Query`] using the [`AccountClient`] bound via [`QueryClient::with_client`].
    ///
    /// # Panics
    /// Panics if this [`QueryClient`] was not constructed with [`QueryClient::with_client`] or
    /// [`QueryClient::with_options`] with `Some(client)`.
    pub fn watch_bound<Q, V>(&self, query: Q, cx: &mut Context<V>) -> QueryHandle<Q>
    where
        Q: Query,
        V: 'static,
    {
        let client = self.inner.default_client.clone().expect(
            "QueryClient::watch_bound requires a client bound via QueryClient::with_client",
        );
        self.watch(query, client, cx)
    }

    /// Marks a specific cached [`Query`] stale and schedules a batched 100ms refetch if watched.
    pub fn invalidate<Q: Query>(&self, query: &Q) {
        if let Some(resource) = Q::RESOURCE {
            self.record_invalidated_resource(resource.to_string());
        }
        let key = CacheKey::new(query.clone());
        let mut store = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(entry) = store.entries.get_mut(&key) {
            entry.invalidated = true;
            store.dirty_keys.insert(key);
            if let Some(tx) = &store.command_tx {
                let _ = tx.send(CacheCommand::ScheduleBatch);
            }
        }
    }

    /// Marks every cached [`Query`] associated with `resource` stale and schedules a 100ms batched refetch.
    pub fn invalidate_resource(&self, resource: impl Into<String>) {
        let resource = resource.into();
        self.record_invalidated_resource(resource.clone());

        let mut store = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        let keys: Vec<CacheKey> = store
            .resource_index
            .get(&resource)
            .map(|set| set.iter().cloned().collect())
            .unwrap_or_default();
        if keys.is_empty() {
            return;
        }
        for key in keys {
            if let Some(entry) = store.entries.get_mut(&key) {
                entry.invalidated = true;
                store.dirty_keys.insert(key);
            }
        }
        if let Some(tx) = &store.command_tx {
            let _ = tx.send(CacheCommand::ScheduleBatch);
        }
    }

    /// Immediately clears cached `data` and removes all entries for `resource` (e.g. on `access_revoked`).
    pub fn purge_resource(&self, resource: &str, cx: &mut App) {
        let to_purge = self.take_entries_for_resource(resource);
        for (entity, purge_fn) in to_purge {
            purge_fn(&entity, cx);
        }
    }

    /// Removes all entries for `resource` from the cache immediately and dispatches entity
    /// resets onto the GPUI foreground coordinator (for use from realtime callbacks without `&mut App`).
    pub fn purge_resource_deferred(&self, resource: impl Into<String>) {
        let resource = resource.into();
        let to_purge = self.take_entries_for_resource(&resource);
        if to_purge.is_empty() {
            return;
        }
        let store = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(tx) = &store.command_tx {
            let _ = tx.send(CacheCommand::PurgeEntities(to_purge));
        }
    }

    /// Connects an [`AccountRealtime`] handle to this [`QueryClient`]:
    /// - [`InvalidationEvent::Invalidate`] triggers 100ms batched resource invalidation.
    /// - [`InvalidationEvent::AccessRevoked`] immediately removes cached entries and clears entities.
    pub fn bind_realtime(&self, realtime: &AccountRealtime) -> RealtimeSubscription {
        let client = self.clone();
        realtime.on_invalidation(move |event| match event {
            InvalidationEvent::Invalidate { resource } => {
                client.invalidate_resource(resource.clone());
            }
            InvalidationEvent::AccessRevoked { resource } => {
                client.purge_resource_deferred(resource.clone());
            }
        })
    }

    /// Optimistically mutates cached data for `query` in place and notifies all watching views.
    ///
    /// Returns `true` if a cached value existed and was updated.
    pub fn update_cached_in<Q, F>(&self, query: &Q, cx: &mut App, updater: F) -> bool
    where
        Q: Query,
        Q::Output: Clone,
        F: FnOnce(&mut Q::Output),
    {
        let key = CacheKey::new(query.clone());
        let entity = {
            let store = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            store.entries.get(&key).and_then(|entry| {
                entry
                    .entity
                    .clone()
                    .downcast::<QueryState<Q::Output>>()
                    .ok()
            })
        };
        let Some(entity) = entity else {
            return false;
        };
        let updated = entity.update(cx, |state, cx| {
            let Some(arc) = state.data.as_mut() else {
                return false;
            };
            updater(Arc::make_mut(arc));
            state.updated_at = Some(Instant::now());
            cx.notify();
            true
        });
        if updated {
            let mut store = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(entry) = store.entries.get_mut(&key) {
                entry.updated_at = Some(Instant::now());
            }
        }
        updated
    }

    /// Replaces the cached value for `query` and notifies all watching views.
    ///
    /// Returns `true` if an entry existed in the cache.
    pub fn set_cached<Q: Query>(&self, query: &Q, value: Q::Output, cx: &mut App) -> bool {
        let key = CacheKey::new(query.clone());
        let entity = {
            let store = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            store.entries.get(&key).and_then(|entry| {
                entry
                    .entity
                    .clone()
                    .downcast::<QueryState<Q::Output>>()
                    .ok()
            })
        };
        let Some(entity) = entity else {
            return false;
        };
        let now = Instant::now();
        entity.update(cx, |state, cx| {
            state.data = Some(Arc::new(value));
            state.error = None;
            state.status = FetchStatus::Idle;
            state.updated_at = Some(now);
            cx.notify();
        });
        let mut store = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(entry) = store.entries.get_mut(&key) {
            entry.updated_at = Some(now);
            entry.invalidated = false;
        }
        true
    }

    /// Returns recent invalidated resource names (capped at [`MAX_INVALIDATED_HISTORY`]).
    pub fn invalidated_resources(&self) -> Vec<String> {
        self.inner
            .invalidated_resources
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .cloned()
            .collect()
    }

    /// Returns the number of cached query entries currently stored.
    pub fn cached_entry_count(&self) -> usize {
        self.inner
            .state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .entries
            .len()
    }

    /// Returns whether `query` currently has an entry in the cache.
    pub fn contains<Q: Query>(&self, query: &Q) -> bool {
        let key = CacheKey::new(query.clone());
        self.inner
            .state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .entries
            .contains_key(&key)
    }

    fn record_invalidated_resource(&self, resource: String) {
        let mut history = self
            .inner
            .invalidated_resources
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if history.len() >= MAX_INVALIDATED_HISTORY {
            let excess = history.len() - MAX_INVALIDATED_HISTORY + 1;
            history.drain(..excess);
        }
        history.push_back(resource);
    }

    fn take_entries_for_resource(&self, resource: &str) -> Vec<(AnyEntity, PurgeFn)> {
        let mut store = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        let Some(keys) = store.resource_index.remove(resource) else {
            return Vec::new();
        };
        let mut to_purge = Vec::with_capacity(keys.len());
        for key in keys {
            store.dirty_keys.remove(&key);
            store.trailing_keys.remove(&key);
            if let Some(entry) = store.entries.remove(&key) {
                to_purge.push((entry.entity, entry.purge_fn));
            }
        }
        to_purge
    }

    fn ensure_coordinator(&self, cx: &mut App) {
        let rx = {
            let mut store = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            if store.command_tx.as_ref().is_some_and(|tx| !tx.is_closed()) {
                return;
            }
            let (tx, rx) = mpsc::unbounded_channel();
            store.command_tx = Some(tx);
            rx
        };

        let weak_inner = Arc::downgrade(&self.inner);
        cx.spawn(async move |cx| {
            let mut rx = rx;
            while let Some(cmd) = rx.recv().await {
                let Some(inner) = weak_inner.upgrade() else {
                    break;
                };
                let client = QueryClient { inner };
                match cmd {
                    CacheCommand::ScheduleBatch => {
                        client.schedule_batch_flush(cx);
                    }
                    CacheCommand::PurgeEntities(items) => {
                        cx.update(|app| {
                            for (entity, purge_fn) in items {
                                purge_fn(&entity, app);
                            }
                        });
                    }
                }
            }
        })
        .detach();
    }

    fn get_or_start_query<Q: Query>(
        &self,
        query: Q,
        key: CacheKey,
        client: AccountClient,
        cx: &mut App,
    ) -> Entity<QueryState<Q::Output>> {
        self.ensure_coordinator(cx);

        let existing = {
            let mut store = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            if store.entries.contains_key(&key) {
                let seq = store.next_seq();
                let entry = store.entries.get_mut(&key).expect("entry exists");
                let entity = entry
                    .entity
                    .clone()
                    .downcast::<QueryState<Q::Output>>()
                    .expect("cache key type matches QueryState entity type");
                entry.watchers += 1;
                entry.last_accessed_seq = seq;
                entry.client = client.clone();

                let is_stale = entry.invalidated
                    || entry
                        .updated_at
                        .is_none_or(|t| t.elapsed() >= self.inner.stale_time);
                let should_fetch = !entry.in_flight && is_stale;
                if should_fetch {
                    entry.in_flight = true;
                    entry.invalidated = false;
                }
                Some((entity, should_fetch, entry.generation))
            } else {
                None
            }
        };

        if let Some((entity, should_fetch, generation)) = existing {
            if should_fetch {
                entity.update(cx, |state, cx| {
                    state.status = if state.data.is_some() {
                        FetchStatus::Refreshing
                    } else {
                        FetchStatus::Loading
                    };
                    cx.notify();
                });
                let this = self.clone();
                let entity_for_task = entity.clone();
                cx.spawn(async move |cx| {
                    run_fetch_task(this, key, query, client, entity_for_task, generation, cx).await;
                })
                .detach();
            }
            return entity;
        }

        let entity = cx.new(|_| QueryState::<Q::Output> {
            status: FetchStatus::Loading,
            ..QueryState::default()
        });
        let generation = 1u64;
        let refetch_fn = make_refetch_fn(query.clone());
        let purge_fn = make_purge_fn::<Q::Output>();

        {
            let mut store = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            let seq = store.next_seq();
            store.entries.insert(
                key.clone(),
                CacheEntry {
                    entity: entity.clone().into_any(),
                    client: client.clone(),
                    refetch_fn,
                    purge_fn,
                    resource: Q::RESOURCE,
                    in_flight: true,
                    generation,
                    updated_at: None,
                    invalidated: false,
                    watchers: 1,
                    last_accessed_seq: seq,
                },
            );
            if let Some(resource) = Q::RESOURCE {
                store
                    .resource_index
                    .entry(resource.to_string())
                    .or_default()
                    .insert(key.clone());
            }
            store.evict_idle_entries_if_needed(MAX_IDLE_CACHE_ENTRIES);
        }

        let this = self.clone();
        let entity_for_task = entity.clone();
        cx.spawn(async move |cx| {
            run_fetch_task(this, key, query, client, entity_for_task, generation, cx).await;
        })
        .detach();

        entity
    }

    fn schedule_batch_flush(&self, cx: &mut AsyncApp) {
        {
            let mut store = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            if store.batch_timer_scheduled {
                return;
            }
            store.batch_timer_scheduled = true;
        }

        let this = self.clone();
        let delay = self.inner.batch_window;
        cx.spawn(async move |cx| {
            if !delay.is_zero() {
                cx.background_executor().timer(delay).await;
            }
            this.flush_batch(cx);
        })
        .detach();
    }

    fn flush_batch(&self, cx: &mut AsyncApp) {
        let to_refetch: Vec<(CacheKey, AccountClient, u64, RefetchFn)> = {
            let mut store = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            store.batch_timer_scheduled = false;

            let mut candidates: HashSet<CacheKey> = std::mem::take(&mut store.dirty_keys);
            for key in &store.trailing_keys {
                candidates.insert(key.clone());
            }

            let store = &mut *store;
            let mut ready = Vec::new();
            for key in candidates {
                let Some(entry) = store.entries.get_mut(&key) else {
                    store.trailing_keys.remove(&key);
                    continue;
                };
                if entry.watchers == 0 {
                    store.trailing_keys.remove(&key);
                    continue;
                }
                if entry.in_flight {
                    store.trailing_keys.insert(key);
                } else {
                    store.trailing_keys.remove(&key);
                    entry.in_flight = true;
                    entry.invalidated = false;
                    ready.push((
                        key,
                        entry.client.clone(),
                        entry.generation,
                        Arc::clone(&entry.refetch_fn),
                    ));
                }
            }
            ready
        };

        for (key, account_client, generation, refetch_fn) in to_refetch {
            refetch_fn(self.clone(), key, account_client, generation, cx);
        }
    }

    fn is_current_generation(&self, key: &CacheKey, generation: u64) -> bool {
        let store = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        store
            .entries
            .get(key)
            .is_some_and(|entry| entry.generation == generation)
    }
}

fn make_purge_fn<T: 'static>() -> PurgeFn {
    Arc::new(|any_entity: &AnyEntity, cx: &mut App| {
        if let Ok(entity) = any_entity.clone().downcast::<QueryState<T>>() {
            entity.update(cx, |state, cx| {
                state.data = None;
                state.status = FetchStatus::Idle;
                state.error = None;
                state.updated_at = None;
                cx.notify();
            });
        }
    })
}

fn make_refetch_fn<Q: Query>(query: Q) -> RefetchFn {
    Arc::new(
        move |client: QueryClient,
              key: CacheKey,
              account_client: AccountClient,
              generation: u64,
              cx: &mut AsyncApp| {
            let entity = {
                let store = client.inner.state.lock().unwrap_or_else(|e| e.into_inner());
                store.entries.get(&key).and_then(|entry| {
                    if entry.generation == generation {
                        entry
                            .entity
                            .clone()
                            .downcast::<QueryState<Q::Output>>()
                            .ok()
                    } else {
                        None
                    }
                })
            };
            let Some(entity) = entity else {
                return;
            };

            entity.update(cx, |state, cx| {
                state.status = if state.data.is_some() {
                    FetchStatus::Refreshing
                } else {
                    FetchStatus::Loading
                };
                cx.notify();
            });

            let query_clone = query.clone();
            cx.spawn(async move |cx| {
                run_fetch_task(
                    client,
                    key,
                    query_clone,
                    account_client,
                    entity,
                    generation,
                    cx,
                )
                .await;
            })
            .detach();
        },
    )
}

async fn run_fetch_task<Q: Query>(
    client: QueryClient,
    key: CacheKey,
    query: Q,
    account_client: AccountClient,
    entity: Entity<QueryState<Q::Output>>,
    generation: u64,
    cx: &mut AsyncApp,
) {
    let retry_delay = client.inner.retry_delay;
    let mut attempt = 0usize;

    let result = loop {
        let q = query.clone();
        let c = account_client.clone();
        let outcome = cx
            .background_executor()
            .spawn(async move { q.fetch(&c).await })
            .await;

        match outcome {
            Ok(value) => break Ok(value),
            Err(err) if should_retry_error(attempt, &err) => {
                attempt += 1;
                if !retry_delay.is_zero() {
                    cx.background_executor().timer(retry_delay).await;
                }
                if !client.is_current_generation(&key, generation) {
                    return;
                }
            }
            Err(err) => break Err(err),
        }
    };

    let now = Instant::now();
    let should_schedule_trailing = {
        let mut store = client.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        let has_dirty = store.dirty_keys.contains(&key);
        let has_trailing = store.trailing_keys.contains(&key);

        let Some(entry) = store.entries.get_mut(&key) else {
            return;
        };
        if entry.generation != generation {
            return;
        }

        entry.in_flight = false;
        if result.is_ok() {
            entry.updated_at = Some(now);
            if !has_dirty && !has_trailing {
                entry.invalidated = false;
            }
        }
        has_trailing && entry.watchers > 0
    };

    entity.update(cx, |state, cx| {
        match result {
            Ok(value) => {
                state.data = Some(Arc::new(value));
                state.error = None;
                state.updated_at = Some(now);
            }
            Err(err) => {
                state.error = Some(Arc::new(err));
            }
        }
        state.status = FetchStatus::Idle;
        cx.notify();
    });

    if should_schedule_trailing {
        client.schedule_batch_flush(cx);
    }
}

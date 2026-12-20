//! Unified `Cmd/Ctrl+K` command palette and debounced hybrid search controller.

use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::Duration;

use futures_util::stream::{FuturesUnordered, StreamExt};
use goodbase_client::{ApiError, BoxFuture};
use gpui_kit::{
    App, ClickEvent, Context, EventEmitter, FocusHandle, Focusable, FontWeight, Hsla,
    InteractiveElement as _, IntoElement, KeyDownEvent, ParentElement as _, Render,
    StatefulInteractiveElement as _, Styled as _, Task, Window, div, px,
};
use tokio::sync::mpsc;
use tokio::task::AbortHandle;

use crate::shell::{AccountContext, ShellAction};
use crate::ui::{CompactMetrics, FONT_MONO, FONT_SANS, GoodbaseColors};
use crate::{DesktopApp, SearchProvider, SearchResultItem};

/// Default debounce delay before invoking remote [`SearchProvider`]s.
pub const DEFAULT_SEARCH_DEBOUNCE: Duration = Duration::from_millis(150);

/// Default minimum trimmed query length before triggering remote search.
pub const DEFAULT_MIN_SEARCH_LENGTH: usize = 2;

/// Controls whether activating a palette item opens a preview tab or a kept tab.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OpenBehavior {
    Preview,
    Kept,
}

/// Target action carried by a [`PaletteItem`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PaletteItemKind {
    NavigateScreen {
        key: &'static str,
        params: serde_json::Value,
    },
    ExecuteCommand {
        id: String,
    },
    RemoteResult {
        provider_id: String,
        route_key: &'static str,
        route_params: serde_json::Value,
    },
}

/// Single selectable entry rendered inside the command palette.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PaletteItem {
    pub id: String,
    pub title: String,
    pub subtitle: Option<String>,
    pub group: String,
    pub shortcut: Option<String>,
    pub kind: PaletteItemKind,
}

/// Result produced when activating the selected [`PaletteItem`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PaletteActivation {
    pub item: PaletteItem,
    pub open_behavior: OpenBehavior,
}

impl PaletteActivation {
    /// Returns `true` when this activation should keep the destination tab open.
    pub fn is_kept(&self) -> bool {
        self.open_behavior == OpenBehavior::Kept
    }

    /// Converts navigation and remote-result activations into a [`ShellAction`].
    ///
    /// Returns `None` for [`PaletteItemKind::ExecuteCommand`] entries, which are
    /// dispatched to their registered command handler instead.
    pub fn to_shell_action(&self) -> Option<ShellAction> {
        let kept = self.is_kept();
        match &self.item.kind {
            PaletteItemKind::NavigateScreen { key, params } => Some(ShellAction::Open {
                key,
                params: params.clone(),
                kept,
            }),
            PaletteItemKind::RemoteResult {
                route_key,
                route_params,
                ..
            } => Some(ShellAction::Open {
                key: route_key,
                params: route_params.clone(),
                kept,
            }),
            PaletteItemKind::ExecuteCommand { .. } => None,
        }
    }
}

/// Contiguous section of palette items paired with their flat selection indices.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PaletteGroup {
    pub label: String,
    pub items: Vec<(usize, PaletteItem)>,
}

type ErasedSearchFn = Arc<
    dyn Fn(String, AccountContext) -> BoxFuture<'static, Result<Vec<SearchResultItem>, ApiError>>
        + Send
        + Sync,
>;

/// Cloneable handle to a registered [`SearchProvider`].
#[derive(Clone)]
pub struct ProviderHandle {
    pub id: String,
    pub label: String,
    search: ErasedSearchFn,
}

impl ProviderHandle {
    /// Extracts a cloneable handle from a registered [`SearchProvider`].
    pub fn from_provider(provider: &SearchProvider) -> Self {
        Self {
            id: provider.id.clone(),
            label: provider.label.clone(),
            search: Arc::clone(&provider.search),
        }
    }

    /// Invokes this provider's search future directly.
    pub fn search(
        &self,
        query: String,
        account: AccountContext,
    ) -> BoxFuture<'static, Result<Vec<SearchResultItem>, ApiError>> {
        (self.search)(query, account)
    }
}

/// Non-fatal error reported by one remote [`SearchProvider`] for the active generation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProviderSearchError {
    pub provider_id: String,
    pub provider_label: String,
    pub message: String,
}

/// Grouped results returned by one remote [`SearchProvider`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemoteProviderResults {
    pub provider_id: String,
    pub provider_label: String,
    pub items: Vec<PaletteItem>,
}

/// Outcome of advancing the query on [`HybridSearchCoordinator`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SearchDispatch {
    pub generation: u64,
    pub query: String,
    pub should_search_remote: bool,
    pub debounce: Duration,
}

/// Async result emitted by a background provider task for a specific generation.
#[derive(Debug, Clone)]
pub struct ProviderSearchUpdate {
    pub generation: u64,
    pub provider_index: usize,
    pub provider_id: String,
    pub provider_label: String,
    pub result: Result<Vec<SearchResultItem>, ApiError>,
}

/// Debounced, cancellable coordinator for remote command-palette search providers.
///
/// Every query change advances a monotonic `generation` counter and aborts any
/// in-flight tasks from previous generations. Stale responses that arrive after
/// a newer query are strictly discarded and never overwrite newer results.
pub struct HybridSearchCoordinator {
    debounce: Duration,
    min_search_length: usize,
    generation: u64,
    active_query: String,
    pending_providers: usize,
    provider_order: Vec<String>,
    remote_results: BTreeMap<usize, RemoteProviderResults>,
    errors: Vec<ProviderSearchError>,
    in_flight_aborts: Vec<AbortHandle>,
}

impl Default for HybridSearchCoordinator {
    fn default() -> Self {
        Self::new()
    }
}

impl Drop for HybridSearchCoordinator {
    fn drop(&mut self) {
        self.abort_in_flight();
    }
}

impl HybridSearchCoordinator {
    /// Creates a coordinator with Goodbase's default `150ms` debounce and `2`-char threshold.
    pub fn new() -> Self {
        Self::with_config(DEFAULT_SEARCH_DEBOUNCE, DEFAULT_MIN_SEARCH_LENGTH)
    }

    /// Creates a coordinator with an explicit debounce delay and minimum query length.
    pub fn with_config(debounce: Duration, min_search_length: usize) -> Self {
        Self {
            debounce,
            min_search_length,
            generation: 0,
            active_query: String::new(),
            pending_providers: 0,
            provider_order: Vec::new(),
            remote_results: BTreeMap::new(),
            errors: Vec::new(),
            in_flight_aborts: Vec::new(),
        }
    }

    pub fn debounce(&self) -> Duration {
        self.debounce
    }

    pub fn min_search_length(&self) -> usize {
        self.min_search_length
    }

    pub fn generation(&self) -> u64 {
        self.generation
    }

    pub fn active_query(&self) -> &str {
        &self.active_query
    }

    pub fn is_searching(&self) -> bool {
        self.pending_providers > 0
    }

    /// Advances the monotonic generation, cancels previous in-flight tasks,
    /// clears stale remote state, and reports whether remote search should run.
    pub fn begin_query(
        &mut self,
        query: impl Into<String>,
        provider_count: usize,
    ) -> SearchDispatch {
        self.abort_in_flight();
        self.generation += 1;

        let raw = query.into();
        let trimmed = raw.trim().to_string();
        let should_search_remote =
            trimmed.chars().count() >= self.min_search_length && provider_count > 0;

        self.active_query = trimmed.clone();
        self.provider_order.clear();
        self.remote_results.clear();
        self.errors.clear();
        self.pending_providers = if should_search_remote {
            provider_count
        } else {
            0
        };

        SearchDispatch {
            generation: self.generation,
            query: trimmed,
            should_search_remote,
            debounce: self.debounce,
        }
    }

    /// Schedules a debounced, cancellable async search across `providers`.
    ///
    /// Previous generations are aborted immediately. Feed received
    /// [`ProviderSearchUpdate`] messages into [`Self::apply_update`].
    pub fn schedule_search(
        &mut self,
        query: impl Into<String>,
        providers: &[ProviderHandle],
        account: AccountContext,
    ) -> (
        SearchDispatch,
        mpsc::UnboundedReceiver<ProviderSearchUpdate>,
    ) {
        let dispatch = self.begin_query(query, providers.len());
        self.provider_order = providers
            .iter()
            .map(|provider| provider.id.clone())
            .collect();

        let (tx, rx) = mpsc::unbounded_channel();
        if !dispatch.should_search_remote {
            return (dispatch, rx);
        }

        let generation = dispatch.generation;
        let query_text = dispatch.query.clone();
        let debounce = dispatch.debounce;
        let providers = providers.to_vec();

        let join_handle = crate::shared_tokio_handle().spawn(async move {
            if !debounce.is_zero() {
                tokio::time::sleep(debounce).await;
            }

            let mut tasks = FuturesUnordered::new();
            for (provider_index, provider) in providers.into_iter().enumerate() {
                let query_clone = query_text.clone();
                let account_clone = account.clone();
                tasks.push(async move {
                    let result = provider.search(query_clone, account_clone).await;
                    ProviderSearchUpdate {
                        generation,
                        provider_index,
                        provider_id: provider.id,
                        provider_label: provider.label,
                        result,
                    }
                });
            }

            while let Some(update) = tasks.next().await {
                if tx.send(update).is_err() {
                    break;
                }
            }
        });

        self.in_flight_aborts.push(join_handle.abort_handle());
        (dispatch, rx)
    }

    /// Applies an async [`ProviderSearchUpdate`], returning `false` and discarding
    /// it if its generation has been superseded.
    pub fn apply_update(&mut self, update: ProviderSearchUpdate) -> bool {
        if update.generation != self.generation {
            return false;
        }
        self.accept_provider_response_at(
            update.generation,
            Some(update.provider_index),
            update.provider_id,
            update.provider_label,
            update.result,
        )
    }

    /// Accepts a provider response for `generation`, strictly discarding stale
    /// responses where `generation != self.generation()`.
    pub fn accept_provider_response(
        &mut self,
        generation: u64,
        provider_id: impl Into<String>,
        provider_label: impl Into<String>,
        result: Result<Vec<SearchResultItem>, ApiError>,
    ) -> bool {
        self.accept_provider_response_at(
            generation,
            None,
            provider_id.into(),
            provider_label.into(),
            result,
        )
    }

    fn accept_provider_response_at(
        &mut self,
        generation: u64,
        explicit_slot: Option<usize>,
        provider_id: String,
        provider_label: String,
        result: Result<Vec<SearchResultItem>, ApiError>,
    ) -> bool {
        if generation != self.generation {
            return false;
        }

        self.pending_providers = self.pending_providers.saturating_sub(1);

        let slot = explicit_slot.unwrap_or_else(|| {
            if let Some(pos) = self.provider_order.iter().position(|id| id == &provider_id) {
                pos
            } else {
                let pos = self.provider_order.len();
                self.provider_order.push(provider_id.clone());
                pos
            }
        });

        match result {
            Ok(items) => {
                if items.is_empty() {
                    self.remote_results.remove(&slot);
                } else {
                    let palette_items = items
                        .into_iter()
                        .enumerate()
                        .map(|(index, item)| PaletteItem {
                            id: format!("remote:{generation}:{provider_id}:{index}"),
                            title: item.title,
                            subtitle: item.subtitle,
                            group: provider_label.clone(),
                            shortcut: None,
                            kind: PaletteItemKind::RemoteResult {
                                provider_id: provider_id.clone(),
                                route_key: item.route_key,
                                route_params: item.route_params,
                            },
                        })
                        .collect();

                    self.remote_results.insert(
                        slot,
                        RemoteProviderResults {
                            provider_id,
                            provider_label,
                            items: palette_items,
                        },
                    );
                }
            }
            Err(error) => {
                self.remote_results.remove(&slot);
                self.errors.push(ProviderSearchError {
                    provider_id,
                    provider_label,
                    message: error.to_string(),
                });
            }
        }

        true
    }

    /// Cancels all in-flight remote searches and invalidates pending generations.
    pub fn cancel(&mut self) {
        self.abort_in_flight();
        self.generation += 1;
        self.pending_providers = 0;
        self.provider_order.clear();
        self.remote_results.clear();
        self.errors.clear();
    }

    /// Returns grouped remote results ordered by provider registration order.
    pub fn remote_groups(&self) -> Vec<RemoteProviderResults> {
        self.remote_results.values().cloned().collect()
    }

    /// Returns flattened remote results preserving provider group ordering.
    pub fn remote_items(&self) -> Vec<PaletteItem> {
        self.remote_results
            .values()
            .flat_map(|group| group.items.iter().cloned())
            .collect()
    }

    /// Returns non-fatal errors reported by remote providers for the current generation.
    pub fn errors(&self) -> &[ProviderSearchError] {
        &self.errors
    }

    /// Merges local results first, followed by grouped remote provider results.
    pub fn merge_results(&self, mut local_items: Vec<PaletteItem>) -> Vec<PaletteItem> {
        local_items.extend(self.remote_items());
        local_items
    }

    pub(crate) fn clear_pending_providers(&mut self) {
        self.pending_providers = 0;
    }

    fn abort_in_flight(&mut self) {
        for handle in self.in_flight_aborts.drain(..) {
            handle.abort();
        }
    }
}

pub(crate) fn account_has_access(
    account: &AccountContext,
    permission: Option<&str>,
    scope: Option<&str>,
) -> bool {
    let permission_ok = permission.is_none_or(|required| account.can(required));
    let scope_ok = scope.is_none_or(|required| account.has_scope(required));
    permission_ok && scope_ok
}

/// Scores `candidate` against `query` using case-insensitive subsequence matching.
///
/// Higher scores indicate stronger matches (exact, prefix, contiguous substring,
/// word-boundary subsequence, then scattered subsequence). Returns `None` if `query`
/// is not a case-insensitive subsequence of `candidate`.
pub fn fuzzy_score(query: &str, candidate: &str) -> Option<i64> {
    let query_trimmed = query.trim();
    if query_trimmed.is_empty() {
        return Some(0);
    }

    let query_lower: Vec<char> = query_trimmed.to_lowercase().chars().collect();
    let cand_lower: Vec<char> = candidate.to_lowercase().chars().collect();

    if query_lower.len() > cand_lower.len() {
        return None;
    }

    let mut q_idx = 0usize;
    let mut prev_match: Option<usize> = None;
    let mut score: i64 = 0;

    for (c_idx, &ch) in cand_lower.iter().enumerate() {
        if ch == query_lower[q_idx] {
            score += 20;

            if c_idx == 0 {
                score += 40;
            } else if is_word_separator(cand_lower[c_idx - 1]) {
                score += 30;
            }

            if let Some(prev) = prev_match {
                if c_idx == prev + 1 {
                    score += 25;
                } else {
                    let gap = (c_idx - prev - 1) as i64;
                    score -= gap.min(12);
                }
            } else {
                score -= (c_idx as i64).min(20);
            }

            prev_match = Some(c_idx);
            q_idx += 1;
            if q_idx == query_lower.len() {
                break;
            }
        }
    }

    if q_idx != query_lower.len() {
        return None;
    }

    let query_str: String = query_lower.iter().collect();
    let cand_str: String = cand_lower.iter().collect();
    if cand_str == query_str {
        score += 1000;
    } else if cand_str.starts_with(&query_str) {
        score += 400;
    } else if cand_str.contains(&query_str) {
        score += 200;
    }

    score -= (cand_lower.len() - query_lower.len()) as i64;
    Some(score)
}

fn is_word_separator(ch: char) -> bool {
    matches!(ch, ' ' | '-' | '_' | '/' | ':' | '.')
}

fn score_palette_item(query: &str, item: &PaletteItem) -> Option<i64> {
    let title_score = fuzzy_score(query, &item.title);
    let subtitle_score = item
        .subtitle
        .as_deref()
        .and_then(|subtitle| fuzzy_score(query, subtitle))
        .map(|score| score - 150);
    let group_score = fuzzy_score(query, &item.group).map(|score| score - 250);

    [title_score, subtitle_score, group_score]
        .into_iter()
        .flatten()
        .max()
}

/// Stateful controller powering the desktop command palette.
///
/// Automatically collects accessible sidebar screens (`"Go to <label>"`) and
/// registered commands from [`DesktopApp`], performs case-insensitive fuzzy
/// filtering, tracks keyboard selection, and merges debounced remote results
/// from [`HybridSearchCoordinator`].
pub struct PaletteController {
    local_items: Vec<PaletteItem>,
    filtered_local: Vec<PaletteItem>,
    merged_items: Vec<PaletteItem>,
    providers: Vec<ProviderHandle>,
    coordinator: HybridSearchCoordinator,
    query: String,
    selected_index: usize,
}

impl PaletteController {
    /// Builds a controller populated with accessible screens, commands, and
    /// remote search providers from `app` for `account`.
    pub fn new(app: &DesktopApp, account: &AccountContext) -> Self {
        Self::with_coordinator(app, account, HybridSearchCoordinator::new())
    }

    /// Builds a controller with a custom-configured [`HybridSearchCoordinator`].
    pub fn with_coordinator(
        app: &DesktopApp,
        account: &AccountContext,
        coordinator: HybridSearchCoordinator,
    ) -> Self {
        let local_items = build_local_items(app, account);
        let providers = app
            .search_providers()
            .iter()
            .map(ProviderHandle::from_provider)
            .collect();
        let filtered_local = local_items.clone();
        let merged_items = coordinator.merge_results(filtered_local.clone());

        Self {
            local_items,
            filtered_local,
            merged_items,
            providers,
            coordinator,
            query: String::new(),
            selected_index: 0,
        }
    }

    pub fn query(&self) -> &str {
        &self.query
    }

    pub fn local_items(&self) -> &[PaletteItem] {
        &self.local_items
    }

    pub fn filtered_local_items(&self) -> &[PaletteItem] {
        &self.filtered_local
    }

    /// Returns merged results: filtered local items first, then grouped remote results.
    pub fn items(&self) -> &[PaletteItem] {
        &self.merged_items
    }

    /// Returns items organized into contiguous visual groups paired with flat indices.
    pub fn grouped_items(&self) -> Vec<PaletteGroup> {
        let mut groups: Vec<PaletteGroup> = Vec::new();
        for (index, item) in self.merged_items.iter().enumerate() {
            if let Some(last) = groups.last_mut()
                && last.label == item.group
            {
                last.items.push((index, item.clone()));
                continue;
            }
            groups.push(PaletteGroup {
                label: item.group.clone(),
                items: vec![(index, item.clone())],
            });
        }
        groups
    }

    pub fn selected_index(&self) -> usize {
        self.selected_index
    }

    pub fn set_selected_index(&mut self, index: usize) {
        if self.merged_items.is_empty() {
            self.selected_index = 0;
        } else {
            self.selected_index = index.min(self.merged_items.len() - 1);
        }
    }

    pub fn selected_item(&self) -> Option<&PaletteItem> {
        self.merged_items.get(self.selected_index)
    }

    /// Moves selection to the next item, wrapping around to the top.
    pub fn move_next(&mut self) {
        if self.merged_items.is_empty() {
            self.selected_index = 0;
            return;
        }
        self.selected_index = (self.selected_index + 1) % self.merged_items.len();
    }

    /// Moves selection to the previous item, wrapping around to the bottom.
    pub fn move_prev(&mut self) {
        if self.merged_items.is_empty() {
            self.selected_index = 0;
            return;
        }
        self.selected_index = if self.selected_index == 0 {
            self.merged_items.len() - 1
        } else {
            self.selected_index - 1
        };
    }

    /// Activates the currently selected item with `behavior` (`Enter` -> `Preview`,
    /// `Shift+Enter` -> `Kept`).
    pub fn activate(&self, behavior: OpenBehavior) -> Option<PaletteActivation> {
        self.selected_item().cloned().map(|item| PaletteActivation {
            item,
            open_behavior: behavior,
        })
    }

    /// Activates the item at `index` with `behavior`.
    pub fn activate_index(
        &mut self,
        index: usize,
        behavior: OpenBehavior,
    ) -> Option<PaletteActivation> {
        let item = self.merged_items.get(index)?.clone();
        self.selected_index = index;
        Some(PaletteActivation {
            item,
            open_behavior: behavior,
        })
    }

    /// Updates the search query, re-scores local items, resets selection to `0`,
    /// and advances the [`HybridSearchCoordinator`] generation.
    pub fn set_query(&mut self, query: impl Into<String>) -> SearchDispatch {
        self.query = query.into();
        self.filtered_local = filter_local_items(&self.local_items, &self.query);
        self.selected_index = 0;
        let dispatch = self
            .coordinator
            .begin_query(self.query.clone(), self.providers.len());
        self.rebuild_merged_items();
        dispatch
    }

    /// Updates the search query and spawns debounced, cancellable async tasks
    /// for all registered remote search providers.
    pub fn schedule_remote_search(
        &mut self,
        query: impl Into<String>,
        account: AccountContext,
    ) -> (
        SearchDispatch,
        mpsc::UnboundedReceiver<ProviderSearchUpdate>,
    ) {
        self.query = query.into();
        self.filtered_local = filter_local_items(&self.local_items, &self.query);
        self.selected_index = 0;
        let result = self
            .coordinator
            .schedule_search(self.query.clone(), &self.providers, account);
        self.rebuild_merged_items();
        result
    }

    /// Applies an async [`ProviderSearchUpdate`], ignoring superseded generations.
    pub fn apply_remote_update(&mut self, update: ProviderSearchUpdate) -> bool {
        let accepted = self.coordinator.apply_update(update);
        if accepted {
            self.rebuild_merged_items();
        }
        accepted
    }

    /// Accepts a direct provider response for `generation`, ignoring stale generations.
    pub fn accept_remote_results(
        &mut self,
        generation: u64,
        provider_id: impl Into<String>,
        provider_label: impl Into<String>,
        result: Result<Vec<SearchResultItem>, ApiError>,
    ) -> bool {
        let accepted = self.coordinator.accept_provider_response(
            generation,
            provider_id,
            provider_label,
            result,
        );
        if accepted {
            self.rebuild_merged_items();
        }
        accepted
    }

    /// Cancels any active remote search and clears remote results.
    pub fn cancel_remote_search(&mut self) {
        self.coordinator.cancel();
        self.rebuild_merged_items();
    }

    pub fn is_searching(&self) -> bool {
        self.coordinator.is_searching()
    }

    pub fn generation(&self) -> u64 {
        self.coordinator.generation()
    }

    pub fn provider_errors(&self) -> &[ProviderSearchError] {
        self.coordinator.errors()
    }

    pub fn providers(&self) -> &[ProviderHandle] {
        &self.providers
    }

    pub fn coordinator(&self) -> &HybridSearchCoordinator {
        &self.coordinator
    }

    pub fn coordinator_mut(&mut self) -> &mut HybridSearchCoordinator {
        &mut self.coordinator
    }

    fn rebuild_merged_items(&mut self) {
        self.merged_items = self.coordinator.merge_results(self.filtered_local.clone());
        if self.merged_items.is_empty() {
            self.selected_index = 0;
        } else if self.selected_index >= self.merged_items.len() {
            self.selected_index = self.merged_items.len() - 1;
        }
    }
}

fn build_local_items(app: &DesktopApp, account: &AccountContext) -> Vec<PaletteItem> {
    let mut screens: Vec<_> = app
        .screens()
        .values()
        .filter_map(|screen| {
            let sidebar = screen.sidebar.as_ref()?;
            if !account_has_access(
                account,
                screen.permission.as_deref(),
                screen.scope.as_deref(),
            ) {
                return None;
            }
            Some((sidebar.order, sidebar.label.as_str(), screen, sidebar))
        })
        .collect();

    screens.sort_by(|a, b| (a.0, a.1, a.2.key).cmp(&(b.0, b.1, b.2.key)));

    let mut items: Vec<PaletteItem> = screens
        .into_iter()
        .map(|(_, _, screen, sidebar)| {
            let subtitle = (!sidebar.section.is_empty()).then(|| sidebar.section.clone());
            PaletteItem {
                id: format!("screen:{}", screen.key),
                title: format!("Go to {}", sidebar.label),
                subtitle,
                group: "Navigation".to_string(),
                shortcut: None,
                kind: PaletteItemKind::NavigateScreen {
                    key: screen.key,
                    params: serde_json::Value::Null,
                },
            }
        })
        .collect();

    for command in app.commands() {
        if !account_has_access(
            account,
            command.permission.as_deref(),
            command.scope.as_deref(),
        ) {
            continue;
        }
        items.push(PaletteItem {
            id: format!("command:{}", command.id),
            title: command.label.clone(),
            subtitle: None,
            group: "Commands".to_string(),
            shortcut: command.shortcut.clone(),
            kind: PaletteItemKind::ExecuteCommand {
                id: command.id.clone(),
            },
        });
    }

    items
}

fn filter_local_items(local_items: &[PaletteItem], query: &str) -> Vec<PaletteItem> {
    if query.trim().is_empty() {
        return local_items.to_vec();
    }

    let mut group_order: Vec<String> = Vec::new();
    let mut by_group: BTreeMap<usize, Vec<(i64, usize, PaletteItem)>> = BTreeMap::new();

    for (index, item) in local_items.iter().enumerate() {
        let Some(score) = score_palette_item(query, item) else {
            continue;
        };
        let group_idx = if let Some(pos) = group_order.iter().position(|g| g == &item.group) {
            pos
        } else {
            let pos = group_order.len();
            group_order.push(item.group.clone());
            pos
        };
        by_group
            .entry(group_idx)
            .or_default()
            .push((score, index, item.clone()));
    }

    type ScoredEntry = (i64, usize, PaletteItem);
    type RankedGroup = (i64, usize, Vec<ScoredEntry>);

    let mut ranked_groups: Vec<RankedGroup> = by_group
        .into_iter()
        .map(|(group_idx, mut entries)| {
            entries.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.cmp(&b.1)));
            let best_score = entries.first().map_or(i64::MIN, |entry| entry.0);
            (best_score, group_idx, entries)
        })
        .collect();

    ranked_groups.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.cmp(&b.1)));

    ranked_groups
        .into_iter()
        .flat_map(|(_, _, entries)| entries.into_iter().map(|(_, _, item)| item))
        .collect()
}

/// Events emitted by [`CommandPaletteView`] when an item is activated or dismissed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CommandPaletteEvent {
    Activated(Box<PaletteActivation>),
    Dismissed,
}

/// Compact GPUI modal overlay for the Goodbase `Cmd/Ctrl+K` command palette.
pub struct CommandPaletteView {
    controller: PaletteController,
    account: Option<AccountContext>,
    focus_handle: FocusHandle,
    placeholder: String,
    _remote_search_task: Option<Task<()>>,
}

impl EventEmitter<CommandPaletteEvent> for CommandPaletteView {}

impl Focusable for CommandPaletteView {
    fn focus_handle(&self, _cx: &App) -> FocusHandle {
        self.focus_handle.clone()
    }
}

impl CommandPaletteView {
    /// Creates a new command palette overlay backed by `controller`.
    pub fn new(controller: PaletteController, cx: &mut Context<Self>) -> Self {
        Self {
            controller,
            account: None,
            focus_handle: cx.focus_handle(),
            placeholder: "Type a command or search...".to_string(),
            _remote_search_task: None,
        }
    }

    /// Creates a command palette overlay wired to `app` and `account` with live remote search.
    pub fn for_app(app: &DesktopApp, account: AccountContext, cx: &mut Context<Self>) -> Self {
        let controller = PaletteController::new(app, &account);
        Self::new(controller, cx).with_account(account)
    }

    /// Attaches an [`AccountContext`] so remote search providers execute asynchronously.
    pub fn with_account(mut self, account: AccountContext) -> Self {
        self.account = Some(account);
        self
    }

    pub fn controller(&self) -> &PaletteController {
        &self.controller
    }

    pub fn controller_mut(&mut self) -> &mut PaletteController {
        &mut self.controller
    }

    pub fn set_query(
        &mut self,
        query: impl Into<String>,
        cx: &mut Context<Self>,
    ) -> SearchDispatch {
        let dispatch = if let Some(account) = self.account.clone() {
            let (dispatch, mut rx) = self.controller.schedule_remote_search(query, account);
            if dispatch.should_search_remote {
                let generation = dispatch.generation;
                let task = cx.spawn(async move |this, cx| {
                    while let Some(update) = rx.recv().await {
                        let should_continue = this
                            .update(cx, |view, cx| {
                                if view.controller.apply_remote_update(update) {
                                    cx.notify();
                                }
                            })
                            .is_ok();
                        if !should_continue {
                            return;
                        }
                    }
                    let _ = this.update(cx, |view, cx| {
                        if view.controller.generation() == generation
                            && view.controller.is_searching()
                        {
                            view.controller.coordinator_mut().clear_pending_providers();
                            cx.notify();
                        }
                    });
                });
                self._remote_search_task = Some(task);
            } else {
                self._remote_search_task = None;
            }
            dispatch
        } else {
            self._remote_search_task = None;
            let dispatch = self.controller.set_query(query);
            if dispatch.should_search_remote {
                self.controller.coordinator_mut().clear_pending_providers();
            }
            dispatch
        };
        cx.notify();
        dispatch
    }

    pub fn move_next(&mut self, cx: &mut Context<Self>) {
        self.controller.move_next();
        cx.notify();
    }

    pub fn move_prev(&mut self, cx: &mut Context<Self>) {
        self.controller.move_prev();
        cx.notify();
    }

    pub fn activate(
        &mut self,
        behavior: OpenBehavior,
        cx: &mut Context<Self>,
    ) -> Option<PaletteActivation> {
        let activation = self.controller.activate(behavior)?;
        cx.emit(CommandPaletteEvent::Activated(Box::new(activation.clone())));
        cx.notify();
        Some(activation)
    }

    pub fn activate_index(
        &mut self,
        index: usize,
        behavior: OpenBehavior,
        cx: &mut Context<Self>,
    ) -> Option<PaletteActivation> {
        let activation = self.controller.activate_index(index, behavior)?;
        cx.emit(CommandPaletteEvent::Activated(Box::new(activation.clone())));
        cx.notify();
        Some(activation)
    }

    pub fn dismiss(&mut self, cx: &mut Context<Self>) {
        self._remote_search_task = None;
        self.controller.cancel_remote_search();
        cx.emit(CommandPaletteEvent::Dismissed);
        cx.notify();
    }

    fn handle_key_down(
        &mut self,
        event: &KeyDownEvent,
        _window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let modifiers = event.keystroke.modifiers;
        match event.keystroke.key.as_str() {
            "escape" => self.dismiss(cx),
            "down" => self.move_next(cx),
            "up" => self.move_prev(cx),
            "enter" => {
                let behavior = if modifiers.shift {
                    OpenBehavior::Kept
                } else {
                    OpenBehavior::Preview
                };
                let _ = self.activate(behavior, cx);
            }
            "backspace" => {
                let mut next = self.controller.query().to_string();
                if next.pop().is_some() {
                    let _ = self.set_query(next, cx);
                }
            }
            _ => {
                if !modifiers.control
                    && !modifiers.platform
                    && !modifiers.alt
                    && let Some(key_char) = event.keystroke.key_char.as_deref()
                    && !key_char.is_empty()
                    && !key_char.chars().any(char::is_control)
                {
                    let mut next = self.controller.query().to_string();
                    next.push_str(key_char);
                    let _ = self.set_query(next, cx);
                }
            }
        }
    }
}

impl Render for CommandPaletteView {
    fn render(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let colors = GoodbaseColors::for_app(cx);
        let selected_index = self.controller.selected_index();
        let groups = self.controller.grouped_items();
        let query = self.controller.query();
        let is_searching = self.controller.is_searching();
        let provider_errors = self.controller.provider_errors().to_vec();

        let mut header = div()
            .flex()
            .flex_row()
            .items_center()
            .gap(px(8.0))
            .h(CompactMetrics::TOP_BAR_HEIGHT)
            .px(px(12.0))
            .bg(colors.base_200)
            .border_b(CompactMetrics::HAIRLINE_BORDER)
            .border_color(colors.line)
            .child(
                div()
                    .flex_shrink_0()
                    .font_family(FONT_MONO)
                    .text_size(CompactMetrics::BODY_TEXT)
                    .font_weight(FontWeight::BOLD)
                    .text_color(colors.primary)
                    .child("$"),
            )
            .child(
                div()
                    .flex_1()
                    .min_w(px(0.0))
                    .font_family(FONT_SANS)
                    .text_size(CompactMetrics::BODY_TEXT)
                    .text_color(if query.is_empty() {
                        colors.text_muted
                    } else {
                        colors.base_content
                    })
                    .truncate()
                    .child(if query.is_empty() {
                        self.placeholder.clone()
                    } else {
                        query.to_string()
                    }),
            );

        if is_searching {
            header = header.child(
                div()
                    .flex_shrink_0()
                    .font_family(FONT_MONO)
                    .text_size(CompactMetrics::UPPERCASE_LABEL)
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(colors.primary)
                    .whitespace_nowrap()
                    .child("SEARCHING"),
            );
        }

        header = header.child(key_badge("ESC", &colors));

        let mut body = div()
            .id("palette-results")
            .flex()
            .flex_col()
            .w_full()
            .max_h(px(360.0))
            .overflow_y_scroll()
            .py(px(6.0))
            .gap(px(4.0));

        if groups.is_empty() {
            body = body.child(
                div()
                    .px(px(12.0))
                    .py(px(16.0))
                    .font_family(FONT_SANS)
                    .text_size(CompactMetrics::BODY_TEXT)
                    .text_color(colors.text_muted)
                    .child("No matching commands or results."),
            );
        } else {
            for group in groups {
                let mut section = div().flex().flex_col().w_full().gap(px(2.0)).child(
                    div()
                        .px(px(12.0))
                        .pt(px(4.0))
                        .pb(px(2.0))
                        .font_family(FONT_MONO)
                        .text_size(CompactMetrics::UPPERCASE_LABEL)
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(colors.text_muted)
                        .child(format!("// {}", group.label.to_uppercase())),
                );

                for (global_index, item) in group.items {
                    let is_selected = global_index == selected_index;
                    let row_bg = if is_selected {
                        colors.primary.opacity(0.14)
                    } else {
                        colors.base_100
                    };
                    let row_border = if is_selected {
                        colors.primary.opacity(0.55)
                    } else {
                        Hsla::transparent_black()
                    };
                    let title_color = if is_selected {
                        colors.primary
                    } else {
                        colors.base_content
                    };

                    let mut text_col = div()
                        .flex()
                        .flex_col()
                        .flex_1()
                        .min_w(px(0.0))
                        .gap(px(1.0))
                        .child(
                            div()
                                .font_family(FONT_SANS)
                                .text_size(CompactMetrics::BODY_TEXT)
                                .font_weight(if is_selected {
                                    FontWeight::SEMIBOLD
                                } else {
                                    FontWeight::NORMAL
                                })
                                .text_color(title_color)
                                .truncate()
                                .child(item.title),
                        );

                    if let Some(subtitle) = item.subtitle {
                        text_col = text_col.child(
                            div()
                                .font_family(FONT_MONO)
                                .text_size(CompactMetrics::MONO_METADATA)
                                .text_color(colors.text_muted)
                                .truncate()
                                .child(subtitle),
                        );
                    }

                    let mut row = div()
                        .id(("palette-row", global_index))
                        .flex()
                        .flex_row()
                        .items_center()
                        .justify_between()
                        .gap(px(8.0))
                        .min_h(CompactMetrics::ROW_HEIGHT)
                        .px(px(10.0))
                        .py(px(4.0))
                        .rounded(CompactMetrics::BUTTON_RADIUS)
                        .bg(row_bg)
                        .border(CompactMetrics::HAIRLINE_BORDER)
                        .border_color(row_border)
                        .cursor_pointer()
                        .on_click(cx.listener(move |this, event: &ClickEvent, _window, cx| {
                            let behavior = if event.modifiers().shift {
                                OpenBehavior::Kept
                            } else {
                                OpenBehavior::Preview
                            };
                            let _ = this.activate_index(global_index, behavior, cx);
                        }))
                        .child(text_col);

                    if let Some(shortcut) = item.shortcut {
                        row = row.child(key_badge(&shortcut, &colors));
                    }

                    section = section.child(div().px(px(6.0)).child(row));
                }

                body = body.child(section);
            }
        }

        if !provider_errors.is_empty() {
            let summary = provider_errors
                .iter()
                .map(|err| format!("{}: {}", err.provider_label, err.message))
                .collect::<Vec<_>>()
                .join(" · ");
            body = body.child(
                div()
                    .px(px(12.0))
                    .pt(px(4.0))
                    .font_family(FONT_MONO)
                    .text_size(CompactMetrics::UPPERCASE_LABEL)
                    .text_color(colors.warning)
                    .truncate()
                    .child(format!("SEARCH WARNING: {summary}")),
            );
        }

        let footer = div()
            .flex()
            .flex_row()
            .items_center()
            .justify_between()
            .gap(px(12.0))
            .h(CompactMetrics::STATUS_BAR_HEIGHT)
            .px(px(12.0))
            .bg(colors.base_200)
            .border_t(CompactMetrics::HAIRLINE_BORDER)
            .border_color(colors.line)
            .child(
                div()
                    .flex()
                    .flex_row()
                    .items_center()
                    .gap(px(10.0))
                    .child(shortcut_hint("↑↓", "Navigate", &colors))
                    .child(shortcut_hint("Enter", "Preview", &colors))
                    .child(shortcut_hint("Shift+Enter", "Keep tab", &colors)),
            )
            .child(shortcut_hint("Esc", "Close", &colors));

        div()
            .id("goodbase-command-palette")
            .track_focus(&self.focus_handle)
            .on_key_down(cx.listener(Self::handle_key_down))
            .absolute()
            .inset_0()
            .flex()
            .flex_col()
            .items_center()
            .pt(px(64.0))
            .px(px(16.0))
            .bg(colors.base_content.opacity(0.25))
            .child(
                div()
                    .flex()
                    .flex_col()
                    .w(px(560.0))
                    .max_w(px(560.0))
                    .rounded(CompactMetrics::PANEL_RADIUS)
                    .bg(colors.base_100)
                    .border(CompactMetrics::HAIRLINE_BORDER)
                    .border_color(colors.line)
                    .overflow_hidden()
                    .child(header)
                    .child(body)
                    .child(footer),
            )
    }
}

fn key_badge(label: &str, colors: &GoodbaseColors) -> gpui_kit::Div {
    div()
        .flex_shrink_0()
        .px(px(5.0))
        .py(px(1.0))
        .rounded(CompactMetrics::BADGE_RADIUS)
        .bg(colors.base_100)
        .border(CompactMetrics::HAIRLINE_BORDER)
        .border_color(colors.line)
        .font_family(FONT_MONO)
        .text_size(CompactMetrics::UPPERCASE_LABEL)
        .font_weight(FontWeight::MEDIUM)
        .text_color(colors.text_muted)
        .whitespace_nowrap()
        .child(label.to_string())
}

fn shortcut_hint(keys: &str, label: &str, colors: &GoodbaseColors) -> gpui_kit::Div {
    div()
        .flex()
        .flex_row()
        .items_center()
        .gap(px(4.0))
        .child(key_badge(keys, colors))
        .child(
            div()
                .font_family(FONT_MONO)
                .text_size(CompactMetrics::UPPERCASE_LABEL)
                .text_color(colors.text_muted)
                .whitespace_nowrap()
                .child(label.to_string()),
        )
}

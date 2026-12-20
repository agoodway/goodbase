macro_rules! catalog {
    ($($variant:ident => ($code:literal, $message:literal)),+ $(,)?) => {
        #[derive(Clone, Copy, Debug, Eq, PartialEq)]
        pub(in crate::runtime) enum Code { $($variant),+ }

        impl Code {
            pub(in crate::runtime) fn fields(self) -> (&'static str, &'static str) {
                match self { $(Self::$variant => ($code, $message)),+ }
            }

            pub(in crate::runtime) fn parse(code: &str) -> Option<Self> {
                match code { $($code => Some(Self::$variant),)+ _ => None }
            }
        }
    };
}

catalog! {
    InvalidRequest => ("invalid_request", "Check the operation, arguments and limits."),
    InvalidWorktree => ("invalid_worktree", "Select a valid GoodBase checkout."),
    UnsupportedPlatform => ("unsupported_platform", "Local Runtime requires Linux."),
    Disabled => ("disabled", "Runtime is disabled."),
    NotRunning => ("not_running", "Check app selection, enable Runtime and restart."),
    AmbiguousInstance => ("ambiguous_instance", "Run runtime discover and select --instance."),
    DiscoveryLimit => ("discovery_limit", "Pin a known instance or check ownership before cleaning up stale sockets."),
    UnsafeEndpoint => ("unsafe_endpoint", "Check local socket ownership and permissions."),
    IdentityMismatch => ("identity_mismatch", "Check the selected worktree and instance."),
    StaleInstance => ("stale_instance", "Run runtime discover and select a live instance."),
    UnsupportedVersion => ("unsupported_version", "Check the Runtime protocol version."),
    ProtocolError => ("protocol_error", "Invalid Runtime frame."),
    AccessDenied => ("access_denied", "Access denied."),
    UnknownComponent => ("unknown_component", "Check the component catalog."),
    ProcessGone => ("process_gone", "Refresh the process list."),
    Unsupported => ("unsupported", "Unsupported operation."),
    ScanLimit => ("scan_limit", "Narrow the scan or request direct detail."),
    ResponseTooLarge => ("response_too_large", "The result exceeds the response limit."),
    Busy => ("busy", "Runtime is busy."),
    Timeout => ("timeout", "Runtime deadline expired."),
    Disconnected => ("disconnected", "Runtime disconnected."),
    Unavailable => ("unavailable", "Runtime is unavailable."),
    ProviderFailed => ("provider_failed", "Component provider failed."),
    InvalidProjection => ("invalid_projection", "Invalid Runtime projection."),
    Internal => ("internal", "Internal Runtime error."),
    ScopeTooBroad => ("scope_too_broad", "Select fewer modules or exact MFAs."),
    SnapshotExpired => ("snapshot_expired", "Capture a new observation."),
    UnsupportedSelector => ("unsupported_selector", "Choose a supported observation selector."),
    TargetNotFound => ("target_not_found", "Wait for the connected target and retry."),
    TargetAmbiguous => ("target_ambiguous", "Select one connected target with a fresh tag."),
    TargetBusy => ("target_busy", "The target already has an active selection."),
    TargetLost => ("target_lost", "Reconnect and select the target again."),
    Capacity => ("capacity", "Observation capacity is exhausted."),
    KeyConflict => ("key_conflict", "Use the original options or a different retry key."),
    InvalidLimit => ("invalid_limit", "Check the observation limits."),
    ObservationOpen => ("observation_open", "Wait for the observation to seal."),
    ObservationExpiredOrUnknown => ("observation_expired_or_unknown", "Check the observation ID or capture a new observation."),
    RecorderRestarted => ("recorder_restarted", "Select the current recorder and capture again."),
    SnapshotChanged => ("snapshot_changed", "Read the latest sealed revision."),
    SnapshotEvicted => ("snapshot_evicted", "Start a fresh read of the retained history."),
    CursorExpired => ("cursor_expired", "Start a fresh traversal."),
    InvalidCursor => ("invalid_cursor", "Check the cursor and original filters."),
    InvalidManifest => ("invalid_manifest", "Check the workload manifest and observation IDs."),
    InvalidTrial => ("invalid_trial", "Invalid verification trial."),
    InvalidRun => ("invalid_run", "Check the verification run and its digest."),
    EvaluatorUnavailable => ("evaluator_unavailable", "Run from a trusted checkout with the verification task compiled."),
    OutputLimit => ("output_limit", "The verification result exceeds the output limit."),
    UnknownFocus => ("unknown_focus", "Select an invocation in this observation."),
    CheckpointLost => ("checkpoint_lost", "The recorder checkpoint expired. Capture a new observation."),
    InvalidSelector => ("invalid_selector", "Choose explicit trace modules or exact functions."),
    Forbidden => ("forbidden", "Runtime permission required."),
    UnsupportedOtp => ("unsupported_otp", "Tracing is unavailable on this OTP release."),
    StaleEpoch => ("stale_epoch", "Select an observation in the current recorder epoch."),
    TargetGone => ("target_gone", "Select a live process or view."),
    ScopeMismatch => ("scope_mismatch", "Select the target bound to this observation."),
    ObservationClosed => ("observation_closed", "Select an open observation with sufficient time remaining."),
    RateLimited => ("rate_limited", "The Runtime rate limit was reached."),
    RequestConflict => ("request_conflict", "Use the original request or select a new request ID."),
    ObservationSinkUnavailable => ("observation_sink_unavailable", "Trace storage is unavailable."),
    CleanupUnconfirmed => ("cleanup_unconfirmed", "Trace cleanup could not be confirmed."),
    NotFound => ("not_found", "Runtime evidence was not found."),
    HistoryEvicted => ("history_evicted", "Part of the requested history has expired."),
    LoadedCodeChanged => ("code_changed", "Loaded code changed. Plan the trace again."),
    SinkBackpressure => ("sink_backpressure", "Trace storage could not keep up."),
    LimitExceeded => ("limit_exceeded", "Narrow the selection to fit the response limit."),
    InvalidFile => ("invalid_file", "Check the verification file."),
    InvalidPolicy => ("invalid_policy", "Check the verification policy."),
}

impl Code {
    pub(in crate::runtime) fn retryable(self) -> bool {
        matches!(
            self,
            Self::Busy
                | Self::Timeout
                | Self::Disconnected
                | Self::Unavailable
                | Self::TargetNotFound
                | Self::TargetBusy
                | Self::Capacity
        )
    }
}

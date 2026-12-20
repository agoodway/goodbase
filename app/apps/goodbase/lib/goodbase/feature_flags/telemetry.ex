defmodule GoodBase.FeatureFlags.Telemetry do
  @moduledoc """
  Telemetry helpers for `GoodBase.FeatureFlags`.

  Events:

    * `[:goodbase, :feature_flags, :load]` — emitted when a flag is loaded from
      Postgres (on cache miss or when caching is disabled). Measurements:
      `%{duration: native_time}`. Metadata: `%{flag_name: String.t(), status:
      :found | :missing, override_count: non_neg_integer()}`.
    * `[:goodbase, :feature_flags, :load, :error]` — emitted when loading a flag
      from Postgres fails. Ends in `:error` so `GoodBase.DebugLog` captures it
      at `:error` level. Measurements: `%{duration: native_time}`. Metadata:
      `%{flag_name: String.t(), reason: term()}`.
    * `[:goodbase, :feature_flags, :changed]` — emitted after commit when a flag
      or any of its overrides changes. Measurements: `%{system_time: integer()}`.
      Metadata: `%{action: atom(), flag_name: String.t(), flag_id: Ecto.UUID.t()}`.
  """

  @load_event [:goodbase, :feature_flags, :load]
  @load_error_event [:goodbase, :feature_flags, :load, :error]
  @changed_event [:goodbase, :feature_flags, :changed]

  @doc "Event name for feature flag database load errors (registered with `GoodBase.DebugLog`)."
  @spec load_error_event() :: [:telemetry.event_name() | atom()]
  def load_error_event, do: @load_error_event

  @doc "Emits a cache-miss database load event."
  @spec emit_load(String.t(), :found | :missing, non_neg_integer(), integer()) :: :ok
  def emit_load(flag_name, status, override_count, duration)
      when is_binary(flag_name) and status in [:found, :missing] and is_integer(override_count) and
             is_integer(duration) do
    :telemetry.execute(
      @load_event,
      %{duration: duration},
      %{flag_name: flag_name, status: status, override_count: override_count}
    )
  end

  @doc "Emits a database load error event."
  @spec emit_load_error(String.t(), term(), integer(), map()) :: :ok
  def emit_load_error(flag_name, reason, duration, extra_metadata \\ %{})
      when is_binary(flag_name) and is_integer(duration) and is_map(extra_metadata) do
    :telemetry.execute(
      @load_error_event,
      %{duration: duration},
      Map.merge(%{flag_name: flag_name, reason: reason}, extra_metadata)
    )
  end

  @doc "Emits a post-commit mutation event."
  @spec emit_changed(atom(), String.t(), Ecto.UUID.t()) :: :ok
  def emit_changed(action, flag_name, flag_id)
      when is_atom(action) and is_binary(flag_name) and is_binary(flag_id) do
    :telemetry.execute(
      @changed_event,
      %{system_time: System.system_time()},
      %{action: action, flag_name: flag_name, flag_id: flag_id}
    )
  end
end

defmodule GoodBase.DebugLog.Settings do
  @moduledoc """
  The debug log's operational settings, read from
  `config :goodbase, GoodBase.DebugLog`. Superadmins override `:enabled` and
  `:retention_days` at `/admin/settings` (`GoodBase.Settings.Sources.DebugLog`),
  unless `DEBUG_LOG_ENABLED` or `DEBUG_LOG_RETENTION_DAYS` is set.

    * `:enabled` - whether events are captured (default `true`)
    * `:retention_days` - how long entries are kept (default `30`)
    * `:capacity` - how many entries may wait to be written (default `128`)
    * `:max_bytes` - the largest encoded `data` an entry may hold (default `65_536`)
    * `:timeout_ms` - the bound on one insert (default `2_000`)
  """

  @defaults [
    enabled: true,
    retention_days: 30,
    capacity: 128,
    max_bytes: 65_536,
    timeout_ms: 2_000
  ]
  @keys Keyword.keys(@defaults)

  @type key :: :enabled | :retention_days | :capacity | :max_bytes | :timeout_ms

  @doc "Returns the value of `key`: its override, its configured value, or its default."
  @spec get(key()) :: boolean() | pos_integer()
  def get(key) when key in [:enabled, :retention_days],
    do: GoodBase.Settings.get("debug_log:#{key}")

  def get(key) when key in @keys, do: configured(key)

  defp configured(key) do
    :goodbase
    |> Application.get_env(GoodBase.DebugLog, [])
    |> Keyword.get(key, Keyword.fetch!(@defaults, key))
  end

  @doc """
  Checks every setting, raising `ArgumentError` for the first bad one.

  `:enabled` must be a boolean and the others positive integers.
  """
  @spec validate!() :: :ok
  def validate! do
    Enum.each(@keys, fn key -> validate!(key, configured(key)) end)
  end

  defp validate!(:enabled, value) when is_boolean(value), do: :ok
  defp validate!(key, value) when key != :enabled and is_integer(value) and value > 0, do: :ok

  defp validate!(key, value) do
    expected = if key == :enabled, do: "true or false", else: "a positive integer"

    raise ArgumentError,
          "config :goodbase, GoodBase.DebugLog, #{key}: must be #{expected}, got: #{inspect(value)}"
  end
end

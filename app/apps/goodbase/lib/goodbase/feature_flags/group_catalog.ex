defmodule GoodBase.FeatureFlags.GroupCatalog do
  @moduledoc """
  The feature flag group catalog: built-in upstream groups, optional-app sources
  listed in `config :goodbase, :extra_feature_flag_group_sources` (keyword map),
  followed by user-app sources listed in
  `config :goodbase, GoodBase.FeatureFlags, group_sources: [...]`.

  Validated at application boot in `GoodBase.Application.start/2`. Unknown group
  keys left behind in Postgres return `false` from `member?/2` rather than
  crashing evaluation.
  """

  alias GoodBase.Accounts.Scope
  alias GoodBase.CatalogContributions
  alias GoodBase.FeatureFlags.Group
  alias GoodBase.FeatureFlags.GroupSources.BuiltIn

  @upstream_sources [BuiltIn]
  @key_format ~r/\A[a-z][a-z0-9_]{0,62}\z/

  @doc "The upstream, optional-app, and configured group sources, in display order."
  @spec sources() :: [module()]
  def sources, do: legacy_sources() ++ CatalogContributions.entries("feature_flags.groups")

  defp legacy_sources, do: @upstream_sources ++ extra_sources() ++ configured_sources()

  defp extra_sources do
    :goodbase
    |> Application.get_env(:extra_feature_flag_group_sources, [])
    |> Keyword.values()
    |> Enum.reject(&(&1 in [nil, false]))
  end

  defp configured_sources do
    :goodbase
    |> Application.get_env(GoodBase.FeatureFlags, [])
    |> Keyword.get(:group_sources, [])
  end

  @doc "Every registered group in display order."
  @spec list() :: [Group.t()]
  def list do
    Enum.flat_map(sources(), & &1.groups())
  end

  @doc "The group with `key`, or `:error`."
  @spec fetch(term()) :: {:ok, Group.t()} | :error
  def fetch(key) when is_binary(key) do
    case Enum.find(list(), &(&1.key == key)) do
      %Group{} = group -> {:ok, group}
      nil -> :error
    end
  end

  def fetch(_other), do: :error

  @doc """
  Whether `scope` belongs to the group named `group_key`.

  Returns `false` if `group_key` is not in the catalog (for instance, an
  orphaned rule from an earlier deploy).
  """
  @spec member?(String.t(), Scope.t()) :: boolean()
  def member?(group_key, %Scope{} = scope) when is_binary(group_key) do
    case fetch(group_key) do
      {:ok, %Group{match: match}} -> match.(scope) == true
      :error -> false
    end
  end

  @doc """
  Checks the group catalog. Raises `ArgumentError` on a configured upstream
  source, an invalid source module, malformed or duplicate keys, empty labels,
  or non-1-arity matchers.
  """
  @spec validate!() :: :ok
  def validate! do
    CatalogContributions.validate!("feature_flags.groups", legacy_sources())

    case Enum.filter(extra_sources() ++ configured_sources(), &(&1 in @upstream_sources)) do
      [] ->
        :ok

      dups ->
        raise ArgumentError,
              "upstream feature flag group sources are always present, remove #{inspect(dups)} " <>
                "from the configured sources"
    end

    keys =
      for source <- sources(),
          :ok = validate_source!(source),
          group <- source.groups() do
        validate_group!(source, group)
      end

    case keys -- Enum.uniq(keys) do
      [] -> :ok
      [dup | _] -> raise ArgumentError, "duplicate feature flag group #{inspect(dup)}"
    end
  end

  defp validate_source!(source) do
    with true <- is_atom(source),
         {:module, _} <- Code.ensure_loaded(source),
         true <- function_exported?(source, :groups, 0) do
      :ok
    else
      _ -> raise ArgumentError, "#{inspect(source)} is not a GoodBase.FeatureFlags.GroupSource"
    end
  end

  defp validate_group!(source, %Group{key: key, label: label, match: match}) do
    unless is_binary(key) and Regex.match?(@key_format, key) do
      raise ArgumentError,
            "feature flag group key #{inspect(key)} must match #{inspect(@key_format)} " <>
              "(#{inspect(source)})"
    end

    unless is_binary(label) and String.trim(label) != "" do
      raise ArgumentError,
            "feature flag group #{inspect(key)} must have a non-empty label (#{inspect(source)})"
    end

    unless is_function(match, 1) do
      raise ArgumentError,
            "feature flag group #{inspect(key)} match must be a 1-arity function (#{inspect(source)})"
    end

    key
  end

  defp validate_group!(source, other) do
    raise ArgumentError,
          "#{inspect(source)} returned #{inspect(other)}, not a GoodBase.FeatureFlags.Group"
  end
end

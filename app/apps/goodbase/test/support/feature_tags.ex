defmodule GoodBase.FeatureTags do
  @moduledoc """
  ExUnit tag exclusions for toggleable core features (`:mcp`, `:horde`,
  `:oauth`, and `:durex`).

  Called from each app's `test/test_helper.exs` so disabling a core feature in
  `config/user_app.exs` (`enabled: false`) skips its tests automatically while
  preserving any `--exclude` or `--include` flags passed to `mix test`.
  """

  @doc "Returns ExUnit tags whose core feature is currently disabled."
  @spec disabled_tags() :: [atom()]
  def disabled_tags do
    []
    |> maybe_add(:mcp, not GoodBase.MCP.enabled?())
    |> maybe_add(:horde, not GoodBase.Horde.enabled?())
    |> maybe_add(:oauth, not GoodBase.Oauth.enabled?())
    |> maybe_add(:durex, not GoodBase.Durex.enabled?())
  end

  @doc "Appends disabled feature tags to ExUnit's `:exclude` list idempotently."
  @spec configure_exclusions() :: :ok
  def configure_exclusions do
    case disabled_tags() do
      [] ->
        :ok

      tags ->
        existing = ExUnit.configuration()[:exclude] || []
        ExUnit.configure(exclude: Enum.uniq(existing ++ tags))
    end
  end

  defp maybe_add(list, tag, true), do: list ++ [tag]
  defp maybe_add(list, _tag, false), do: list
end

defmodule GoodBase.SearchWeb.Palette do
  @moduledoc """
  The ⌘K palette's provider for registered resources that declare
  `expose do command_palette true end`. It searches them under the palette's
  scope with the `:command_palette` profile and maps each hit with an
  internal path to a command that navigates there, grouped under the
  resource's label. Hits without a path are left out.

  The palette keeps its own debounce, two-character minimum, cancellation
  and eight-per-group cap. The `search.palette` hook contributes in the
  original named slot. Set `search: false` in `:extra_command_palette_providers`
  to remove it.
  """
  @behaviour GoodBaseWeb.CommandPalette.Provider
  @behaviour GoodBase.Hooks.Provider

  alias GoodBase.Search
  alias GoodBase.Search.Catalog
  alias GoodBaseWeb.CommandPalette.{Command, Context}

  @per_group 8

  @impl GoodBase.Hooks.Provider
  def handlers,
    do: [GoodBaseWeb.CommandPalette.named_provider_handler(__MODULE__, "search.palette")]

  @impl true
  def search(query, %Context{scope: scope}) do
    resources =
      Enum.filter(
        Catalog.registered(),
        &(:search in Catalog.operations(&1, scope, :command_palette))
      )

    with [_ | _] <- resources,
         {:ok, response} <-
           Search.search(scope, query,
             consumer: :command_palette,
             resources: resources,
             limit: palette_budget(resources),
             highlight: false
           ) do
      commands(response.results, resources)
    else
      _empty_or_error -> []
    end
  end

  defp palette_budget(resources) do
    resources
    |> Enum.map(&min(palette_cap(&1), @per_group))
    |> Enum.sum()
    |> min(Search.Limits.get(:search_max))
  end

  defp palette_cap(resource),
    do: resource.__search__().profiles.command_palette.limit || @per_group

  defp commands(results, resources) do
    labels = Map.new(resources, &{&1.__search__().name, &1.__search__().label})

    for result <- results, Command.internal_path?(result.path) do
      %Command{
        id: "#{result.resource}:#{result.id}",
        title: result.title || result.id,
        subtitle: result.subtitle,
        icon: if(match?("hero-" <> _, result.icon), do: result.icon),
        group: Map.fetch!(labels, result.resource),
        navigate: result.path
      }
    end
  end
end

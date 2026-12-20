defmodule GoodBase.Hooks.Router do
  @moduledoc "Resolves exact Jido routes once at admission, without tenant state."
  alias GoodBase.Hooks.Catalog
  alias Jido.Signal

  @doc "Compiles and verifies the complete candidate index."
  def compile!(catalog) do
    expected =
      for %{kind: :emit} = d <- Catalog.list(catalog), into: %{} do
        ids = Enum.map(Map.get(catalog.handlers, d.key, []), &Catalog.identity/1)
        {d.key, if(d.observation == :account, do: [:observe | ids], else: ids)}
      end

    build(expected, catalog)
  end

  defp build(expected, catalog) do
    plugin_ids = for {_, ids} <- expected, {_, {:plugin, p}, id} <- ids, do: {p, id}

    if Enum.uniq(plugin_ids) != plugin_ids,
      do: raise(ArgumentError, "duplicate plugin event handler")

    routes = for {key, ids} <- expected, id <- ids, do: {key, id}
    router = Signal.Router.new!(routes)

    Map.new(expected, fn {key, ids} ->
      # Release checks run before the Jido extension registry starts.
      sample = %Signal{
        id: "route-check",
        type: key,
        source: catalog.definitions[key].source,
        data: %{}
      }

      matches =
        case Signal.Router.route(router, sample) do
          {:ok, rows} -> Enum.uniq(rows)
          {:error, %{details: %{reason: :no_handlers_found}}} when ids == [] -> []
          _ -> raise ArgumentError, "unable to route #{key}"
        end

      if Enum.sort(matches) != Enum.sort(ids),
        do: raise(ArgumentError, "incomplete routes for #{key}")

      {key, List.delete(matches, :observe)}
    end)
  end
end

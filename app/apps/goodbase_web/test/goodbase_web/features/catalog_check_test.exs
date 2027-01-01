defmodule GoodBaseWeb.Features.CatalogCheckTest do
  # Checks the catalog every app, product and installed plugin configures, in
  # every umbrella run.
  use ExUnit.Case, async: true

  alias GoodBase.Features.{Catalog, Recipes, TagCheck}
  alias GoodBase.TestEnv
  alias GoodBaseWeb.RouterRegistry

  @root Path.expand("../../../../..", __DIR__)

  # The test helper sets installed plugins aside for the rest of the suite.
  # strict: true, because a GoodBase.Features config of the wrong type would
  # otherwise fall back to the defaults, strict included, without raising.
  defp catalog, do: TestEnv.with_host_plugins(fn -> Catalog.build(strict: true) end)

  test "the configured feature catalog has no mistakes" do
    assert %Catalog{problems: []} = catalog()
  end

  test "every unit and outcome a test is tagged with is in the catalog" do
    case TagCheck.problems(catalog(), TagCheck.files(@root), @root) do
      [] -> :ok
      problems -> flunk(Enum.join(problems, "\n"))
    end
  end

  test "every unit route and sidebar path is one a router serves" do
    problems =
      TestEnv.with_host_plugins(fn ->
        served = for router <- RouterRegistry.all(), route <- router.__routes__(), do: route.path
        served = MapSet.new(served, &shape/1)
        stale = &(internal?(&1) and not MapSet.member?(served, shape(&1)))

        files =
          Map.new(Catalog.sources(), fn source ->
            {label(elem(source, 0), elem(source, 1)), elem(source, 1)}
          end)

        units =
          for unit <- Catalog.build(strict: true).units, route <- unit.routes, stale.(route) do
            "unit #{unit.id} lists route #{inspect(route)}, which no router serves. Change it to the page's current path, or remove it, in #{file(files[unit.source], unit.source)}"
          end

        sidebar =
          for {name, path, where} <- sidebar(), stale.(path) do
            "sidebar item #{name} has path #{inspect(path)}, which no router serves. Change it to the page's current path, or remove the item, in #{where}"
          end

        units ++ sidebar
      end)

    case problems do
      [] -> :ok
      problems -> flunk(Enum.join(problems, "\n"))
    end
  end

  test "every browser recipe has its own ID, current paths and labels the catalog declares" do
    root = Path.dirname(@root)

    case Recipes.problems(catalog(), Recipes.load(root), root) do
      [] -> :ok
      problems -> flunk(Enum.map_join(problems, "\n", &"#{&1.source}: #{&1.message}"))
    end
  end

  # Each dynamic segment matches any other, so `:account_slug` in the sidebar
  # matches a router's `:slug`. A query or fragment isn't part of the route.
  defp shape(path) do
    path
    |> String.split(["?", "#"], parts: 2)
    |> hd()
    |> String.split("/", trim: true)
    |> Enum.map(&if(String.starts_with?(&1, ":"), do: ":", else: &1))
  end

  # External URLs, such as documentation links, aren't the host's routes.
  defp internal?("//" <> _), do: false
  defp internal?("/" <> _), do: true
  defp internal?(_), do: false

  defp label(origin, module), do: "#{inspect(module)} (#{origin})"

  defp file(module, fallback) when is_atom(module) and not is_nil(module) do
    case module.module_info(:compile)[:source] do
      nil -> fallback
      source -> Path.relative_to(to_string(source), @root)
    end
  end

  defp file(_module, fallback), do: fallback

  # Plugins' own sidebar items need no check here: boot rejects one whose path
  # the plugin's router doesn't serve.
  defp sidebar do
    for {section, group} <- Application.get_env(:goodbase_web, :dashboard_nav, []),
        is_list(group),
        {key, item} <- Keyword.get(group, :items, []),
        is_list(item),
        path = item[:path],
        is_binary(path) do
      {"#{section}.#{key}", path, config_file(path)}
    end
  end

  # Config files keep no record of where a key was set, so name the files
  # that contain the path.
  defp config_file(path) do
    found =
      for pattern <- ["config/**/*.exs", "apps/*/config/**/*.exs"],
          file <- Path.wildcard(Path.join(@root, pattern)),
          File.read!(file) =~ inspect(path),
          do: Path.relative_to(file, @root)

    case found do
      [] -> "the config :goodbase_web, :dashboard_nav entry that sets it"
      files -> Enum.join(files, " or ")
    end
  end
end

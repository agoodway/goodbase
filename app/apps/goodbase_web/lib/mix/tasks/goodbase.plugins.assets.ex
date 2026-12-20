defmodule Mix.Tasks.Goodbase.Plugins.Assets do
  @moduledoc "Build imports from admitted umbrella and dependency sources before Tailwind and esbuild."
  use Mix.Task
  alias GoodBase.Plugins
  alias GoodBase.Plugins.Registration
  alias GoodBaseWeb.PluginAssets
  alias Phoenix.Component.MacroComponent
  alias Phoenix.LiveView.ColocatedAssets.Entry
  @shortdoc "Generate installed plugin imports"
  @requirements ["compile"]
  @ui ~w(assets root_body root_head browser_router public_router admin_router
         account_on_mount browser_plug command_palette_provider navigation admin_navigation user_menu)a

  @impl true
  def run([]) do
    apps = Mix.Project.apps_paths() || Mix.raise("run from the umbrella root")
    roots = Map.merge(Mix.Project.deps_paths(), apps)

    generate!(
      Plugins.candidate(),
      roots,
      Path.join(Map.fetch!(apps, :goodbase_web), "assets/generated")
    )
  end

  @doc "Replace both entries, including when the last plugin has been removed."
  def generate!(catalog, roots, out) do
    PluginAssets.validate_catalog!(catalog)

    rows =
      for row <- Registration.list(catalog, :assets) do
        root = Map.fetch!(roots, catalog.by_id[row.plugin_id].app)

        check_files!(root, row)
        {row.options, root}
      end

    explicit =
      for {opts, root} <- rows,
          file <- opts.js,
          do: {Path.rootname(Path.basename(file)), Path.join(root, file)}

    imports =
      for {opts, root} <- rows,
          file <- opts.css,
          uniq: true,
          do: "@import #{relative(root, file, out)};\n"

    apps =
      for id <- catalog.order,
          plugin = catalog.by_id[id],
          Enum.any?(plugin.registrations, &(&1.kind in @ui)),
          uniq: true,
          do: plugin.app

    colocated_css =
      for app <- apps,
          css =
            Path.join([
              Mix.Project.build_path(),
              "phoenix-colocated",
              Atom.to_string(app),
              "colocated.css"
            ]),
          File.regular?(css),
          uniq: true,
          do: "@import #{relative(Path.dirname(css), "colocated.css", out)};\n"

    hooks = hook_exports(explicit ++ Enum.flat_map(apps, &entries/1), out)

    sources =
      for app <- apps,
          root = Map.fetch!(roots, app),
          dir <- ["lib", "assets"],
          uniq: true,
          do: "@source #{relative(root, dir, out)};\n"

    colocated_sources =
      for app <- apps,
          dir = Path.join([Mix.Project.build_path(), "phoenix-colocated", Atom.to_string(app)]),
          File.dir?(dir),
          uniq: true,
          do: "@source #{relative(Path.dirname(dir), Atom.to_string(app), out)};\n"

    File.mkdir_p!(out)
    File.write!(Path.join(out, "hooks.js"), ["export {};\n", hooks])

    File.write!(Path.join(out, "plugins.css"), [
      imports,
      colocated_css,
      sources,
      colocated_sources
    ])
  end

  defp hook_exports([], _out), do: []

  defp hook_exports(hooks, out) do
    reserved = MapSet.new(entries(:goodbase_web), &elem(&1, 0))

    {exports, _} =
      hooks
      |> Enum.sort()
      |> Enum.map_reduce(reserved, fn {name, path}, seen ->
        if MapSet.member?(seen, name), do: raise(ArgumentError, "duplicate hook #{name}")
        unless File.regular?(path), do: raise(ArgumentError, "missing colocated hook #{name}")

        export =
          "export {default as #{Jason.encode!(name)}} from #{relative(Path.dirname(path), Path.basename(path), out)};\n"

        {export, MapSet.put(seen, name)}
      end)

    exports
  end

  defp entries(app) do
    _ = Application.load(app)

    for mod <- Application.spec(app, :modules) || [],
        {_, data} <- MacroComponent.get_data(mod),
        %Entry{filename: file, data: %{key: "hooks", name: name}} <-
          data do
      {name,
       Path.join([
         Mix.Project.build_path(),
         "phoenix-colocated",
         Atom.to_string(app),
         inspect(mod),
         file
       ])}
    end
  end

  defp check_files!(root, row) do
    for file <- row.options.js ++ row.options.css do
      unless File.regular?(Path.join(root, file)),
        do: raise(ArgumentError, "#{row.plugin_id} missing asset #{file}")
    end
  end

  defp relative(root, file, out) do
    path = Path.relative_to(Path.expand(file, root), Path.expand(out), force: true)
    Jason.encode!("./" <> path)
  end
end

defmodule Mix.Tasks.Goodbase.Openapi.Export do
  @shortdoc "Exports upstream, plugin, app or all API operations to JSON"
  @moduledoc """
  Run `mix goodbase.openapi.export --scope upstream|plugin|app|all [--plugin PLUGIN_ID] PATH`.
  The default scope is all. When `--scope plugin` is given, `--plugin PLUGIN_ID`
  must name the admitted plugin ID (for example `goodbase.crm`).
  A custom `--spec Module` must implement `spec/0` for the full document and
  `spec/1` for scoped exports.
  """
  use Mix.Task

  alias OpenApiSpex.OpenApi

  @impl Mix.Task
  def run(argv) do
    {opts, args} =
      OptionParser.parse!(argv, strict: [scope: :string, spec: :string, plugin: :string])

    unless length(args) == 1, do: Mix.raise("Expected one output path")
    [path] = args
    scope = Keyword.get(opts, :scope, "all")
    plugin = Keyword.get(opts, :plugin)
    module = Module.concat([Keyword.get(opts, :spec, "GoodBaseWeb.ApiSpec")])
    Mix.Task.run("app.start")

    doc = document(module, scope, plugin)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, [encode(doc, scope, plugin), "\n"])
  end

  defp encode(%OpenApi{paths: paths}, "app", _) when map_size(paths) == 0 do
    ~s({"openapi":"3.0.0","info":{"title":"App API","version":"0.0.0"},"paths":{}})
  end

  defp encode(%OpenApi{paths: paths}, "plugin", plugin) when map_size(paths) == 0 do
    Jason.encode!(%{
      "openapi" => "3.0.0",
      "info" => %{"title" => "GoodBase Plugin (#{plugin}) API", "version" => "0.0.0"},
      "paths" => %{}
    })
  end

  defp encode(doc, _, _) do
    doc |> OpenApi.to_map(vendor_extensions: false) |> Jason.encode_to_iodata!(pretty: true)
  end

  defp document(module, "all", nil), do: module.spec()

  defp document(module, scope, nil) when scope in ["upstream", "app"] do
    require_scoped_spec!(module)
    module.spec(if(scope == "app", do: :app, else: :upstream))
  end

  defp document(module, "plugin", plugin) when is_binary(plugin) and plugin != "" do
    require_scoped_spec!(module)
    module.spec({:plugin, plugin})
  end

  defp document(_, "plugin", _),
    do: Mix.raise("Expected --plugin PLUGIN_ID when using --scope plugin")

  defp document(_, _, plugin) when not is_nil(plugin),
    do: Mix.raise("--plugin may only be used with --scope plugin")

  defp document(_, _, _), do: Mix.raise("Expected --scope upstream, plugin, app or all")

  defp require_scoped_spec!(module) do
    unless Code.ensure_loaded?(module) and function_exported?(module, :spec, 1),
      do: Mix.raise("#{inspect(module)} must implement spec/1 for scoped exports")
  end
end

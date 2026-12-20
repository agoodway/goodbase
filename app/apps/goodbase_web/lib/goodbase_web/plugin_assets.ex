defmodule GoodBaseWeb.PluginAssets do
  @moduledoc "Each JavaScript module exports one default LiveView hook named after its file."
  alias GoodBase.Plugins.Registration

  @doc "Accept only hook modules and stylesheets."
  def validate!(%{kind: :assets, options: %{js: js, css: css}}) do
    if Enum.all?(js, &(Path.extname(&1) in [".js", ".mjs"])) and
         Enum.all?(css, &(Path.extname(&1) == ".css")), do: :ok, else: :error
  end

  @doc "Reject ambiguous hook names before publishing or generating assets."
  def validate_catalog!(catalog) do
    hooks =
      for row <- Registration.list(catalog, :assets),
          file <- row.options.js,
          do: {Path.basename(file, Path.extname(file)), row.plugin_id}

    _owners =
      Enum.reduce(hooks, %{"GoodBaseWebMCP" => "host"}, fn {name, id}, seen ->
        if owner = seen[name],
          do: raise(ArgumentError, "duplicate hook #{name}: #{owner} and #{id}")

        Map.put(seen, name, id)
      end)

    :ok
  end
end

defmodule Mix.Tasks.Goodbase.Mcp.CheckAssets do
  @shortdoc "Checks prebuilt HTML for the configured MCP Apps views"
  @moduledoc """
  Run `mix goodbase.mcp.check_assets` before packaging a release. Checks the
  build-time configuration of both enabled MCP endpoints without starting
  the application. Components with interactive views declare their assets
  with `def __mcp_app_assets__, do: [{:my_app, "show_board"}]`.
  """

  use Mix.Task

  alias GoodBase.MCP

  @requirements ["compile"]

  # Arbor caps the retained term, JSON output and HTTP frame at 1 MiB each.
  # Leave 64 KiB for the request ID, resource URI, metadata and framing.
  @asset_budget 1_048_576 - 65_536

  @impl Mix.Task
  @spec run([String.t()]) :: :ok
  def run([]) do
    declarations = if MCP.enabled?(), do: declared_assets(), else: []

    errors =
      declarations
      |> Enum.map(&elem(&1, 0))
      |> Enum.uniq()
      |> Enum.flat_map(&check/1)

    if errors != [], do: Mix.raise(Enum.join(errors, "\n"))
    :ok
  end

  def run(_args), do: Mix.raise("Usage: mix goodbase.mcp.check_assets")

  @doc false
  @spec declared_assets() :: [{{atom(), String.t()}, module()}]
  def declared_assets do
    account = MCP.server().__goodbase_mcp_components__() ++ MCP.components()

    components =
      if server = MCP.admin_server() do
        account ++ server.__goodbase_mcp_components__() ++ MCP.admin_components()
      else
        account
      end

    owners = components |> Enum.flat_map(&owners/1) |> Enum.uniq()
    for owner <- owners, asset <- assets(owner), do: {asset, owner}
  end

  defp owners(component) do
    resources = component.__mcp_dsl_component__().resources
    [component | Enum.map(resources, & &1.module)]
  end

  defp assets(component) do
    Code.ensure_loaded!(component)

    if function_exported?(component, :__mcp_app_assets__, 0),
      do: component.__mcp_app_assets__(),
      else: []
  end

  defp check({app, tool}) do
    with {:ok, html} <- MCP.View.read(app, tool), :ok <- check_size(html) do
      []
    else
      {:error, :invalid_tool} ->
        ["Invalid MCP Apps tool name for #{inspect(app)}: #{inspect(tool)}"]

      {:error, reason} ->
        [
          "Invalid MCP Apps asset for #{inspect(app)} at " <>
            "app/apps/#{app}/priv/mcp_apps/#{tool}.html (#{describe(reason)}). " <>
            hint(app, tool)
        ]
    end
  end

  # A versioned copy such as `show_board_v1` has no client of its own. Without a
  # visible clients directory (a Docker build context), assume the default layout.
  defp hint(app, tool) do
    client = "clients/mcp-apps/#{app}/#{tool}"
    build = "From the repository root, run: cd #{client} && bun run build"

    case Enum.find(ancestors(File.cwd!()), &File.dir?(Path.join(&1, "clients/mcp-apps"))) do
      nil ->
        build

      root ->
        if File.dir?(Path.join(root, client)),
          do: build,
          else: "No #{client} builds this file. Restore it from the release that shipped it."
    end
  end

  defp ancestors(dir) do
    Stream.unfold(dir, fn
      nil -> nil
      dir -> {dir, if(Path.dirname(dir) == dir, do: nil, else: Path.dirname(dir))}
    end)
  end

  defp check_size(html) do
    cond do
      :erlang.external_size(html) > @asset_budget -> {:error, :too_large}
      not String.valid?(html) -> {:error, :invalid_utf8}
      IO.iodata_length(:json.encode(html)) > @asset_budget -> {:error, :too_large}
      true -> :ok
    end
  end

  defp describe(:too_large),
    do: "too large for MCP; reduce the term and JSON-escaped HTML to #{@asset_budget} bytes each"

  defp describe(:invalid_utf8), do: "invalid UTF-8"
  defp describe(:empty), do: "empty file"
  defp describe(:bad_name), do: "unknown OTP application"
  defp describe(reason), do: :file.format_error(reason)
end

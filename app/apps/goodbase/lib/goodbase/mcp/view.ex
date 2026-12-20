defmodule GoodBase.MCP.View do
  @moduledoc "Reads prebuilt MCP Apps views from their owning OTP applications."

  @doc """
  Reads `priv/mcp_apps/<tool>.html` for use with `GoodBase.MCP.Result.view/3`.
  Pass the component's declared app and tool name, never a resource URI.
  """
  @spec read(atom(), String.t()) :: {:ok, String.t()} | {:error, atom()}
  def read(app, tool) when is_atom(app) and is_binary(tool) do
    with true <- Regex.match?(~r/\A[A-Za-z0-9_.-]+\z/, tool),
         dir when is_list(dir) <- :code.priv_dir(app),
         {:ok, html} <- File.read(Path.join(dir, "mcp_apps/#{tool}.html")) do
      if String.trim_leading(html) == "", do: {:error, :empty}, else: {:ok, html}
    else
      false -> {:error, :invalid_tool}
      {:error, reason} -> {:error, reason}
    end
  end
end

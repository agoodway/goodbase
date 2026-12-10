defmodule GoodBase.MCP.Result do
  @moduledoc "Builds MCP tool results from plain Elixir values."

  alias Arbor.MCP.Apps
  alias Arbor.MCP.Server.Result

  @doc "A successful result carrying `value` as both JSON text and structured content."
  @spec ok(term()) :: map()
  def ok(value) do
    value = jsonable(value)
    Result.structured(Jason.encode!(value), value)
  end

  @doc """
  Like `ok/1`, with `meta` as the result's `_meta`: data for an MCP Apps view
  that the host keeps out of the model's context. `value` is still the text
  and structured content every client sees, so the tool works without a view.
  """
  @spec ok(term(), map()) :: map()
  def ok(value, meta) when is_map(meta) do
    value |> ok() |> Map.put(:_meta, jsonable(meta))
  end

  @doc """
  The `resources/read` contents of an MCP Apps view: `html`, a complete HTML
  document, served at `uri` (`ui://...`) with the `text/html;profile=mcp-app`
  MIME type. `ui` is the view's `_meta.ui` policy (`csp`, `permissions`,
  `domain`, `prefersBorder`). Raises `ArgumentError` on a malformed `uri` or
  `ui`.
  """
  @spec view(String.t(), String.t(), map()) :: map()
  def view(uri, html, ui \\ %{}) do
    case Apps.html(uri, html, ui) do
      {:ok, content} -> %{contents: [content]}
      {:error, reason} -> raise ArgumentError, "invalid MCP Apps view: #{inspect(reason)}"
    end
  end

  @doc "A tool error the calling model can read and correct."
  @spec error(String.t()) :: map()
  def error(message) when is_binary(message), do: Result.error(message)

  @doc "Converts structs, atoms, dates and decimals into JSON-encodable values."
  @spec jsonable(term()) :: term()
  def jsonable(%DateTime{} = value), do: DateTime.to_iso8601(value)
  def jsonable(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  def jsonable(%Decimal{} = value), do: Decimal.to_float(value)
  def jsonable(%_{} = struct), do: struct |> Map.from_struct() |> jsonable()

  def jsonable(map) when is_map(map) do
    Map.new(map, fn {key, value} -> {to_string(key), jsonable(value)} end)
  end

  def jsonable(list) when is_list(list), do: Enum.map(list, &jsonable/1)
  def jsonable(value) when is_boolean(value) or is_nil(value), do: value
  def jsonable(value) when is_atom(value), do: Atom.to_string(value)
  def jsonable(value) when is_binary(value) or is_number(value), do: value
  def jsonable(value), do: inspect(value)
end

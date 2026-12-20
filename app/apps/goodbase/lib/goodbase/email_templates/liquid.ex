defmodule GoodBase.EmailTemplates.Liquid do
  @moduledoc """
  Backwards-compatible alias delegating to `GoodBase.Templates.Liquid`.
  """

  alias GoodBase.Templates.Liquid

  @type code :: Liquid.code()

  @doc "Delegates to `GoodBase.Templates.Liquid.parse/1`."
  @spec parse(String.t()) :: {:ok, Solid.Template.t()} | {:error, :invalid, String.t()}
  defdelegate parse(source), to: Liquid

  @doc "Delegates to `GoodBase.Templates.Liquid.render/3`."
  @spec render(String.t(), map(), keyword()) ::
          {:ok, String.t()} | {:error, code(), String.t()}
  def render(source, variables, opts \\ []), do: Liquid.render(source, variables, opts)

  @doc "Delegates to `GoodBase.Templates.Liquid.render_parsed/3`."
  @spec render_parsed(Solid.Template.t(), map(), keyword()) ::
          {:ok, String.t()} | {:error, code(), String.t()}
  def render_parsed(parsed, variables, opts \\ []),
    do: Liquid.render_parsed(parsed, variables, opts)

  @doc "Delegates to `GoodBase.Templates.Liquid.escape_values/1`."
  @spec escape_values(term()) :: term()
  defdelegate escape_values(value), to: Liquid

  @doc "Delegates to `GoodBase.Templates.Liquid.escape/1`."
  @spec escape(String.t()) :: String.t()
  defdelegate escape(text), to: Liquid
end

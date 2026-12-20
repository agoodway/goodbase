defmodule GoodBase.EmailTemplates.Catalog do
  @moduledoc """
  Backwards-compatible email view of `GoodBase.Templates.Catalog`.
  """

  alias GoodBase.Templates.{Catalog, Template}

  @doc "Registered template sources that provide email templates (or all registered sources)."
  @spec sources() :: [module()]
  defdelegate sources(), to: Catalog

  @doc "Email templates grouped by source, in display order."
  @spec grouped() :: [{module(), [Template.t()]}]
  def grouped, do: Catalog.grouped(kind: "email")

  @doc "Every registered email template, in display order."
  @spec all() :: [Template.t()]
  def all, do: Catalog.all(kind: "email")

  @doc "The email template with `key`, or `:error`."
  @spec fetch(term()) :: {:ok, Template.t()} | :error
  def fetch(key) do
    case Catalog.fetch(key) do
      {:ok, %Template{kind: "email"} = template} -> {:ok, template}
      _ -> :error
    end
  end

  @doc "The email template with `key`. Raises `ArgumentError` for a key outside the catalog."
  @spec fetch!(String.t()) :: Template.t()
  def fetch!(key) do
    case fetch(key) do
      {:ok, template} -> template
      :error -> raise ArgumentError, "unknown email template #{inspect(key)}"
    end
  end

  @doc "Validates the full template and kind catalog."
  @spec validate!() :: :ok
  defdelegate validate!(), to: Catalog
end

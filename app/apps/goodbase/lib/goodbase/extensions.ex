defmodule GoodBase.Extensions do
  @moduledoc "Composes entries registered under optional application keys."

  @doc "Returns enabled entries in registration order."
  @spec entries(atom(), atom()) :: list()
  def entries(key, app \\ :goodbase) do
    entries = Application.get_env(app, key, [])
    unless Keyword.keyword?(entries), do: raise(ArgumentError, "#{key} must be a keyword list")
    entries |> Keyword.values() |> List.flatten() |> Enum.reject(&(&1 in [nil, false]))
  end

  @doc "Raises when two entries share a catalog key."
  @spec unique!(list(), atom()) :: :ok
  def unique!(values, key) do
    unless Enum.uniq(values) == values, do: raise(ArgumentError, "duplicate #{key}")
    :ok
  end
end

defmodule GoodBase.Search.Limits do
  @moduledoc """
  Request bounds shared by local calls, Phoenix, the JSON API and indexing.

      config :goodbase_search, :limits, suggest_max: 10, resolve_max: 50

  Unset keys keep their defaults. Profile limits still apply when tighter.
  """

  @defaults [
    suggest_default: 8,
    suggest_max: 25,
    search_default: 20,
    search_max: 100,
    resolve_max: 100,
    term_max: 500
  ]

  @doc "Returns every limit, raising ArgumentError on an invalid override."
  def all do
    overrides = Application.get_env(:goodbase_search, :limits, [])

    limits =
      case Keyword.validate(overrides, @defaults) do
        {:ok, limits} -> limits
        {:error, keys} -> raise ArgumentError, "unknown search limits #{inspect(keys)}"
      end

    for {key, value} <- limits, not (is_integer(value) and value > 0) do
      raise ArgumentError, "search limit #{key} must be a positive integer"
    end

    for {default, max} <- [suggest_default: :suggest_max, search_default: :search_max],
        limits[default] > limits[max] do
      raise ArgumentError, "search limit #{default} exceeds #{max}"
    end

    Map.new(limits)
  end

  @doc "Returns one limit, such as `get(:resolve_max)`."
  def get(key), do: Map.fetch!(all(), key)
end

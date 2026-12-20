defmodule GoodBaseWeb.LiveFilterParams do
  @moduledoc """
  Prepares URL params and parsed filters for pages that list rows with
  `LiveFilter`.
  """

  @doc """
  Keeps the string values of `params`.

  `LiveFilter` reads strings only; `?kind[]=a` is not a filter.
  """
  @spec string_params(map()) :: map()
  def string_params(params) when is_map(params),
    do: Map.filter(params, fn {_key, value} -> is_binary(value) end)

  @doc """
  Keeps the filters whose operator the filter bar offers.

  An unoffered always-on filter is reset to its default, any other is dropped.
  """
  @spec offered_filters([LiveFilter.Filter.t()]) :: [LiveFilter.Filter.t()]
  def offered_filters(filters) do
    Enum.flat_map(filters, fn filter ->
      cond do
        filter.operator in filter.config.operators -> [filter]
        filter.config.always_on -> [LiveFilter.Filter.new(filter.config)]
        true -> []
      end
    end)
  end
end

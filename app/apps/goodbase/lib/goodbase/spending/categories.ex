defmodule GoodBase.Spending.Categories do
  @moduledoc "Stable spending categories, including those of disabled applications."
  @doc "Returns names that products cannot redefine."
  def reserved, do: ~w(agent support search other)
  @doc "Reads product category names."
  def configured,
    do: Application.get_env(:goodbase, GoodBase.Spending, []) |> Keyword.get(:categories, [])

  @doc "Lists all validated category names."
  def all do
    validate!()
    reserved() ++ configured()
  end

  @doc "Checks the ASCII syntax, independently of registration."
  def valid_slug?(slug), do: is_binary(slug) and Regex.match?(~r/\A[a-z][a-z0-9_]{0,31}\z/, slug)
  @doc "Rejects ambiguous or invalid product configuration."
  def validate! do
    names = configured()

    unless is_list(names) and Enum.all?(names, &valid_slug?/1) and
             Enum.uniq(reserved() ++ names) == reserved() ++ names do
      raise ArgumentError, "invalid or duplicate spending category"
    end

    :ok
  end
end

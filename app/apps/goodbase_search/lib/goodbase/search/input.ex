defmodule GoodBase.Search.Input do
  @moduledoc "Validated listing input returned by `GoodBase.Search.normalize/3`."
  alias GoodBase.Search.Limits

  @enforce_keys [:resource, :term, :filters, :profile]
  defstruct @enforce_keys

  @doc "Casts terms and filters before a resource query is built."
  def normalize(resource, term, opts) do
    with {:ok, term} <- text(term), do: from_text(resource, term, opts)
  end

  @doc "Checks a shared, already normalized term against one target's profile and filters."
  def from_text(resource, term, opts) do
    with {:ok, profile} <- profile(resource, Keyword.get(opts, :profile, :listing)),
         {:ok, filters} <- filters(resource, Keyword.get(opts, :filters, %{})) do
      {:ok, %__MODULE__{resource: resource, term: term, filters: filters, profile: profile}}
    end
  end

  defp profile(resource, requested) do
    case Enum.find(resource.__search__().profiles, fn {key, _} ->
           requested in [key, Atom.to_string(key)]
         end) do
      nil -> invalid(:profile, :unknown)
      {key, profile} -> {:ok, Map.put(profile, :name, key)}
    end
  end

  @doc "Trims the term and checks PostgreSQL text validity and the `:term_max` codepoint cap."
  def text(nil), do: {:ok, ""}

  def text(term) when is_binary(term) do
    if String.valid?(term) and not String.contains?(term, <<0>>) do
      term = String.trim(term)
      max = Limits.get(:term_max)

      if byte_size(term) <= 4 * max and length(String.codepoints(term)) <= max,
        do: {:ok, term},
        else: invalid(:q, :too_long)
    else
      invalid(:q, :invalid)
    end
  end

  def text(_), do: invalid(:q, :invalid)

  defp filters(resource, params) when is_map(params) and not is_struct(params) do
    %{filters: declarations, schema: schema} = resource.__search__()

    Enum.reduce_while(params, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      with {name, spec} <- declaration(declarations, key),
           false <- Map.has_key?(acc, name),
           {:ok, cast} <- cast(spec, value),
           {:ok, typed} when not is_nil(typed) <-
             Ecto.Type.cast(schema.__schema__(:type, name), cast) do
        {:cont, {:ok, Map.put(acc, name, typed)}}
      else
        _ -> {:halt, invalid(key, :invalid_filter)}
      end
    end)
  end

  defp filters(_, _), do: invalid(:filters, :invalid)

  defp declaration(declarations, key) do
    Enum.find(declarations, fn {name, _} -> key in [name, Atom.to_string(name)] end)
  end

  defp cast(_, nil), do: :error
  defp cast({:uuid, _}, value), do: Ecto.UUID.cast(value)

  defp cast({:enum, values}, value) do
    case Enum.find(values, &(value in [&1, Atom.to_string(&1)])) do
      nil -> :error
      atom -> {:ok, Atom.to_string(atom)}
    end
  end

  defp cast({:string, _}, value) when is_binary(value) do
    if String.valid?(value) and not String.contains?(value, <<0>>), do: {:ok, value}, else: :error
  end

  defp cast({type, _}, value), do: Ecto.Type.cast(type, value)

  defp invalid(key, reason), do: {:error, {:validation, %{key => reason}}}
end

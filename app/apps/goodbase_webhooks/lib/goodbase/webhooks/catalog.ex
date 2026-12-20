defmodule GoodBase.Webhooks.Catalog do
  @moduledoc """
  The webhook event type catalog: the source modules listed in
  `config :goodbase_webhooks, GoodBase.Webhooks, sources: [...]`.

  Config is read on every call so the catalog works where the app is not
  started (migrations, release tasks).

  Types are additive: endpoints and stored events name them, so a type is
  never renamed. An endpoint subscribed to a type that left the catalog
  matches nothing.
  """

  alias GoodBase.Webhooks.EventType

  @name_format ~r/\A[a-z][a-z0-9_]{0,62}:[a-z][a-z0-9_]{0,62}\z/

  @doc "The configured sources, in display order."
  @spec sources() :: [module()]
  def sources do
    :goodbase_webhooks
    |> Application.get_env(GoodBase.Webhooks, [])
    |> Keyword.get(:sources, [])
  end

  @doc "Types grouped by source, in display order."
  @spec grouped() :: [{module(), [EventType.t()]}]
  def grouped, do: Enum.map(sources(), &{&1, &1.types()})

  @doc "Every type, in display order."
  @spec all() :: [EventType.t()]
  def all, do: Enum.flat_map(grouped(), &elem(&1, 1))

  @doc "Every type name."
  @spec names() :: MapSet.t(String.t())
  def names, do: MapSet.new(all(), & &1.name)

  @doc "True for the name of a type in the catalog."
  @spec type?(term()) :: boolean()
  def type?(name), do: is_binary(name) and MapSet.member?(names(), name)

  @doc "The type named `name`, or `:error`."
  @spec fetch(term()) :: {:ok, EventType.t()} | :error
  def fetch(name) do
    case Enum.find(all(), &(&1.name == name)) do
      nil -> :error
      type -> {:ok, type}
    end
  end

  @doc "The type named `name`. Raises `ArgumentError` for a name outside the catalog."
  @spec fetch!(String.t()) :: EventType.t()
  def fetch!(name) do
    case fetch(name) do
      {:ok, type} -> type
      :error -> raise ArgumentError, "unknown webhook event type #{inspect(name)}"
    end
  end

  @doc """
  True when an endpoint subscribed to `event_types` receives `type`: one of
  them is `type` itself, or `"<source key>:*"` for `type`'s source.
  """
  @spec matches?([String.t()], String.t()) :: boolean()
  def matches?(event_types, type) when is_list(event_types) and is_binary(type) do
    case String.split(type, ":", parts: 2) do
      [source_key, _name] -> type in event_types or "#{source_key}:*" in event_types
      _other -> false
    end
  end

  @doc """
  Checks the catalog. Raises `ArgumentError` on a module that is not a
  source, a malformed type name or one without its source's prefix, a
  duplicate name, or a sample that is not a string-keyed map that encodes
  to JSON.
  """
  @spec validate!() :: :ok
  def validate! do
    Enum.each(sources(), &validate_source!/1)

    if Enum.any?(sources(), &(&1.key() == "cdc" and &1 != GoodBase.Webhooks.CDCSource)),
      do: raise(ArgumentError, "reserved webhook source cdc")

    names =
      for source <- sources(), type <- source.types() do
        validate_type!(source, source.key(), type)
        type.name
      end

    case names -- Enum.uniq(names) do
      [] -> :ok
      [dup | _] -> raise ArgumentError, "duplicate webhook event type #{inspect(dup)}"
    end
  end

  defp validate_source!(source) do
    with true <- is_atom(source),
         {:module, _} <- Code.ensure_loaded(source),
         true <- function_exported?(source, :key, 0),
         true <- function_exported?(source, :name, 0),
         true <- function_exported?(source, :types, 0) do
      :ok
    else
      _ -> raise ArgumentError, "#{inspect(source)} is not a GoodBase.Webhooks.Source"
    end
  end

  defp validate_type!(source, key, %EventType{name: name, sample: sample}) do
    unless is_binary(name) and String.starts_with?(name, key <> ":") and
             Regex.match?(@name_format, name) do
      raise ArgumentError,
            "webhook event type #{inspect(name)} must be \"#{key}:<name>\" in lowercase " <>
              "letters, digits and _ (#{inspect(source)})"
    end

    unless string_keyed?(sample) and match?({:ok, _}, Jason.encode(sample)) do
      raise ArgumentError,
            "webhook event type #{inspect(name)} needs a sample that is a string-keyed " <>
              "map encodable as JSON"
    end

    :ok
  end

  defp validate_type!(source, _key, other) do
    raise ArgumentError,
          "#{inspect(source)} returned #{inspect(other)}, not a GoodBase.Webhooks.EventType"
  end

  defp string_keyed?(map) when is_map(map) and not is_struct(map) do
    Enum.all?(map, fn {key, value} -> is_binary(key) and string_keyed?(value) end)
  end

  defp string_keyed?(list) when is_list(list), do: Enum.all?(list, &string_keyed?/1)
  defp string_keyed?(value) when is_struct(value), do: false
  defp string_keyed?(_scalar), do: true
end

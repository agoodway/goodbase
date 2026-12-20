defmodule GoodBase.Runtime.Tracing.Manager.Request do
  @moduledoc false
  alias GoodBase.Runtime.Contract.{Fields, Frame}
  alias GoodBase.Runtime.Observation.Schema

  @scope ~w(observation_id process_id view_id modules mfas duration_ms max_events)
  @defaults %{"modules" => [], "mfas" => [], "duration_ms" => 5000, "max_events" => 100}
  @module_name ~r/\A[A-Z][a-zA-Z0-9_]*(?:\.[A-Z][a-zA-Z0-9_]*)*\z/
  @mfa ~r/\A([A-Z][a-zA-Z0-9_]*(?:\.[A-Z][a-zA-Z0-9_]*)*)\.[a-z_][a-zA-Z0-9_]*[?!]?\/(0|[1-9][0-9]{0,2})\z/

  @doc "Validates trace parameters, applies operation defaults and sorts and deduplicates selectors."
  @spec normalize(term(), term()) :: {:ok, map()} | {:error, atom()}
  def normalize(op, params)
      when op in ["trace.plan", "trace.start"] and is_map(params) and map_size(params) <= 7 do
    p = Map.merge(@defaults, params)

    cond do
      not scope?(op, p) -> {:error, :invalid_request}
      not selectors?(p) -> {:error, :invalid_selector}
      byte_size(Jason.encode!(params)) > Frame.limit(:request) -> {:error, :invalid_request}
      true -> {:ok, Map.new(p, &canonical/1)}
    end
  end

  def normalize("trace.read", params) when is_map(params) do
    page = Map.merge(%{"limit" => 25, "cursor" => nil}, params)

    if Fields.object?(page, %{
         "limit" => &(&1 in 1..100),
         "cursor" => &cursor?/1,
         "trace_id" => &Schema.id?(&1, "tr_")
       }), do: {:ok, page}, else: {:error, :invalid_request}
  end

  def normalize(op, %{"trace_id" => id} = p)
      when op in ["trace.status", "trace.stop"] and map_size(p) == 1 do
    if Schema.id?(id, "tr_"), do: {:ok, p}, else: {:error, :invalid_request}
  end

  def normalize(_, _), do: {:error, :invalid_request}

  defp scope?(op, p) do
    allowed = if op == "trace.start", do: ["request_id" | @scope], else: @scope

    Enum.all?(Map.keys(p), &(&1 in allowed)) and observation?(p["observation_id"]) and
      target?(p) and p["duration_ms"] in 100..15_000 and p["max_events"] in 1..500 and
      (op == "trace.plan" or key?(p["request_id"]))
  end

  defp target?(%{"process_id" => _, "view_id" => _}), do: false
  defp target?(%{"process_id" => id}), do: Fields.id?(:process, id)
  defp target?(%{"view_id" => id}), do: Schema.id?(id, "lv_")
  defp target?(_), do: false

  defp selectors?(%{"modules" => modules, "mfas" => mfas}) do
    Fields.list?(modules, 16, &module?/1) and Fields.list?(mfas, 16, &mfa?/1) and
      (length(modules) + length(mfas)) in 1..16
  end

  defp canonical({k, list}) when is_list(list), do: {k, Enum.sort(Enum.uniq(list))}
  defp canonical(pair), do: pair

  @doc "Checks the format of both the epoch and observation parts of an observation ID."
  def observation?(<<"obs_", hex::binary-size(32), "_", suffix::binary-size(32)>>),
    do: Schema.id?(hex, "") and Schema.id?(suffix, "")

  def observation?(_), do: false

  @doc "Accepts request IDs of 1 to 64 ASCII letters, digits, underscores or hyphens."
  def key?(v),
    do: is_binary(v) and byte_size(v) in 1..64 and Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, v)

  @doc "Accepts `nil` for the first page or a cursor with valid characters and at most 2,048 bytes."
  def cursor?(nil), do: true

  def cursor?(v),
    do: is_binary(v) and byte_size(v) in 1..2048 and Regex.match?(~r/\A[A-Za-z0-9_.=-]+\z/, v)

  @doc "Checks the syntax and 256-byte limit of a module selector without loading the module."
  def module?(v), do: is_binary(v) and byte_size(v) in 1..256 and Regex.match?(@module_name, v)

  @doc "Checks a `Module.function/arity` selector for valid syntax, at most 256 bytes and arity up to 255."
  def mfa?(v) when is_binary(v) and byte_size(v) in 1..256 do
    case Regex.run(@mfa, v) do
      [_, _, arity] -> String.to_integer(arity) <= 255
      _ -> false
    end
  end

  def mfa?(_), do: false

  @doc "Extracts the module name from a selector already validated by `mfa?/1`."
  def module_name(mfa), do: Enum.at(Regex.run(@mfa, mfa), 1)
end

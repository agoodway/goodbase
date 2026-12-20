defmodule GoodBase.Runtime.Observation.Repo do
  @moduledoc """
  Projects one Ecto SQL completion for EMIT. Bind the callback to the exact
  telemetry event at registration. Only EMIT attaches and stages events.
  """

  alias GoodBase.Runtime.Diagnostics.Equality
  alias GoodBase.Runtime.Observation.Event

  @event [:goodbase, :repo, :query]
  @registered %{@event => %{GoodBase.Repo => "GoodBase.Repo"}}
  @components [
    queue_time: "queue_us",
    query_time: "query_us",
    decode_time: "decode_us",
    idle_time: "idle_us"
  ]
  @max_native System.convert_time_unit(9_223_372_036_854_775_807, :microsecond, :native)

  @type registrations :: %{[atom()] => %{module() => binary()}}
  @type result ::
          {:ok, map(), non_neg_integer() | nil, [binary()], Event.equality()}
          | :ignore
          | {:error, :projection}

  @doc "Binds a full event name to trusted Repo aliases also registered with Schema."
  @spec callback([atom()], registrations(), Equality.policy()) :: (term(), term() -> result())
  def callback(event \\ @event, registrations \\ @registered, policy \\ :disabled) do
    repos = Map.get(registrations, event, %{})
    &project(&1, &2, repos, policy)
  end

  @doc "Projects the default GoodBase Repo query event with equality disabled by default."
  @spec project(term(), term(), Equality.policy()) :: result()
  def project(measurements, metadata, policy \\ :disabled),
    do: project(measurements, metadata, @registered[@event], policy)

  defp project(measurements, %{type: :ecto_sql_query, repo: repo} = metadata, repos, policy)
       when is_atom(repo) and is_map_key(repos, repo) do
    timings = if is_map(measurements), do: measurements, else: %{}
    duration = micros(Map.get(timings, :total_time))
    {operation, equality} = Equality.project(policy, repo, Map.get(metadata, :query))

    attrs = %{
      "repo" => Map.fetch!(repos, repo),
      "operation" => operation,
      "result" => outcome(Map.get(metadata, :result))
    }

    attrs =
      Enum.reduce(@components, attrs, fn {source, field}, acc ->
        case micros(Map.get(timings, source)) do
          nil -> acc
          value -> Map.put(acc, field, value)
        end
      end)

    flags = if is_nil(duration), do: ["timing_missing"], else: []

    flags =
      if equality == :disabled and operation in ["SELECT", "other"],
        do: ["equality_unavailable" | flags],
        else: flags

    {:ok, attrs, duration, flags, equality}
  catch
    _, _ -> {:error, :projection}
  end

  defp project(_, _, _, _), do: :ignore

  defp micros(value) when is_integer(value) and value in 0..@max_native,
    do: System.convert_time_unit(value, :native, :microsecond)

  defp micros(_), do: nil

  defp outcome({:ok, _}), do: "ok"
  defp outcome({:error, _}), do: "error"
  defp outcome(_), do: "unknown"
end

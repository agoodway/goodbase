defmodule GoodBase.Observability.Coverage do
  @moduledoc """
  What both reports, `GoodBase.Observability.Counts` and
  `GoodBase.Observability.Summary`, say about their evidence, and the report
  lock they share. Each report finds a minute's reasons in its own query; this
  module turns those reasons into answers to three separate questions:

    * `recorded`: some heartbeat for the operation arrived.
    * `complete`: every expected node reported every minute, without loss.
      `:unknown` when nothing defines the expected nodes (no
      `expected_nodes`) and no minute is known to be short.
    * `comparable`: recorded, and no minute carries any reason, so builds can
      be compared. An unexpected node or two collectors on one node leave the
      expected nodes complete but the counts doubtful, so not comparable.
  """

  @codes Map.new(
           ~w(no_roster missing_node unexpected_node overlap missing_heartbeat partial loss expired not_recorded no_collector restore cutover outage)a,
           &{Atom.to_string(&1), &1}
         )
  @doubt [:unexpected_node, :overlap]
  @lock "goodbase_observability:report"

  @type answers :: %{recorded: boolean(), complete: boolean() | :unknown, comparable: boolean()}

  @doc "Combines a point's minute evidence without counting repeated reasons twice."
  @spec reasons([String.t()]) :: [atom()]
  def reasons(codes) do
    codes
    |> Enum.flat_map(&String.split(&1, ",", trim: true))
    |> Enum.uniq()
    |> Enum.map(&Map.fetch!(@codes, &1))
    |> Enum.sort()
  end

  @doc "The three answers for a window whose minutes carry `reasons`."
  @spec answers(boolean(), [atom()]) :: answers()
  def answers(recorded, reasons) do
    %{recorded: recorded, complete: complete(reasons), comparable: recorded and reasons == []}
  end

  @doc "The answers when nothing could be read."
  @spec unknown() :: answers()
  def unknown, do: %{recorded: false, complete: :unknown, comparable: false}

  defp complete(reasons) do
    cond do
      Enum.any?(reasons, &(&1 not in [:no_roster | @doubt])) -> false
      :no_roster in reasons -> :unknown
      true -> true
    end
  end

  @doc """
  How far a units report bucket's counts hold: `:complete` when exact for the
  nodes that reported, `:partial` when a lower bound, `:unknown` when they may
  also be too high. A missing roster alone leaves counts exact for the nodes seen.
  """
  @spec bounds([atom()]) :: :complete | :partial | :unknown
  def bounds(reasons) do
    cond do
      Enum.any?(reasons, &(&1 in @doubt)) -> :unknown
      complete(reasons) == false -> :partial
      true -> :complete
    end
  end

  @doc """
  Takes the report lock for the rest of the transaction, waiting at most `wait`
  milliseconds. With `0` it never waits. Returns `{:error, :busy}` when another
  report holds it.
  """
  @spec lock(module(), non_neg_integer()) :: :ok | {:error, :busy}
  def lock(repo, 0) do
    sql = "SELECT pg_try_advisory_xact_lock(hashtextextended('#{@lock}', 0))"

    case repo.query!(sql, [], log: false, telemetry_event: nil, timeout: 5_000).rows do
      [[true]] -> :ok
      [[false]] -> {:error, :busy}
    end
  end

  def lock(repo, wait) when is_integer(wait) and wait > 0 do
    opts = [log: false, telemetry_event: nil, timeout: 5_000]
    repo.query!("SELECT set_config('lock_timeout', $1, true)", [Integer.to_string(wait)], opts)
    repo.query!("SELECT pg_advisory_xact_lock(hashtextextended('#{@lock}', 0))", [], opts)
    :ok
  rescue
    error in Postgrex.Error ->
      if error.postgres[:code] == :lock_not_available,
        do: {:error, :busy},
        else: reraise(error, __STACKTRACE__)
  end

  @doc "Coalesces adjacent minutes with identical evidence across chart boundaries."
  @spec intervals(DateTime.t(), [String.t()]) :: [map()]
  def intervals(start, codes) do
    {gaps, _} =
      codes
      |> Enum.chunk_by(& &1)
      |> Enum.map_reduce(start, fn [code | _] = group, first ->
        stop = DateTime.add(first, length(group), :minute)
        gap = if code != "", do: %{start: first, end: stop, reasons: reasons([code])}
        {gap, stop}
      end)

    Enum.reject(gaps, &is_nil/1)
  end

  @doc "A missing roster alone cannot establish loss or completeness."
  @spec point([atom()]) :: :partial | :unknown | :complete
  def point([]), do: :complete
  def point([:no_roster]), do: :unknown
  def point(_), do: :partial

  @doc "Any known loss takes precedence over uncertainty."
  @spec combine([atom()]) :: :partial | :unknown | :complete
  def combine(states) do
    cond do
      :partial in states -> :partial
      states == [] or :unknown in states -> :unknown
      true -> :complete
    end
  end
end

defmodule GoodBase.Runtime.Observation.Jobs do
  @moduledoc """
  Opt-in local job evidence. Configure EMIT with jobs: Jobs.callback().
  Only an observed successful enqueue under a root establishes a handoff.
  A task signal is independent even inside a wrapped execution.
  """

  alias GoodBase.Runtime.Observation.Emitter.Context
  alias GoodBase.Runtime.Observation.Jobs.Associations

  @labels %{
    {"job.enqueue", "job"} => MapSet.new(["DeliverJob"]),
    {"job.perform", "job"} => MapSet.new(["DeliverJob"])
  }
  @max 9_223_372_036_854_775_807

  @derive {Inspect, only: []}
  @enforce_keys [:edges, :key]
  defstruct @enforce_keys

  @type t :: %__MODULE__{edges: map(), key: <<_::256>>}

  @doc "Binds a private run key to the store epoch and allocates edges in the emitter owner."
  @spec callback() :: (binary() -> t())
  def callback do
    seed = :crypto.strong_rand_bytes(32)

    fn epoch ->
      %__MODULE__{edges: Associations.new(), key: :crypto.mac(:hmac, :sha256, seed, epoch)}
    end
  end

  @doc "Closed job vocabulary shared by enqueue points and attempt spans."
  @spec labels() :: map()
  def labels, do: @labels

  @doc "Reclaims inactive associations from the existing attachment health check."
  @spec expire(t(), integer()) :: non_neg_integer()
  def expire(jobs, time), do: Associations.expire(jobs.edges, time)

  @doc "Installs the edge before staging so a dropped enqueue cannot reparent its worker."
  @spec enqueue(map(), map(), integer()) :: map()
  def enqueue(config, meta, time) do
    links = Context.point(config, :job, time)
    {job, flags} = label(meta)
    result = outcome(meta[:result])

    run =
      if result == "ok" do
        id = handle(config.jobs.key, meta[:run_id])
        associate(config, id, links, time)
        id
      end

    %{
      kind: "job.enqueue",
      links: links,
      run: run,
      attrs: %{"job" => job, "result" => result},
      flags: flags
    }
  end

  defp associate(config, nil, _, _), do: Context.loss(config, :job, :mapping_lost)

  defp associate(config, run, %{"root_id" => root, "span_id" => span}, time) do
    case Associations.put(config.jobs.edges, run, root, span, time) do
      :ok -> :ok
      :mapping_lost -> Context.loss(config, :job, :mapping_lost)
    end
  end

  defp associate(_, _, _, _), do: :ok

  @doc "Constructs a fresh invocation frame using only a confirmed run handoff."
  @spec perform(map(), map(), integer()) :: map()
  def perform(config, meta, time) do
    run = handle(config.jobs.key, meta[:run_id])
    {job, flags} = label(meta)

    attrs =
      %{"job" => job}
      |> number("task_index", meta[:task_index], 0)
      |> number("attempt", meta[:attempt], 1)

    {links, flags} =
      case Associations.get(config.jobs.edges, run, time) do
        nil -> {Context.root(), ["enqueue_unknown" | flags]}
        {root, parent} -> {Context.child(root, parent, "enqueue_run"), flags}
      end

    %{kind: "job.perform", links: links, run: run, attrs: attrs, flags: flags}
  end

  @doc "Projects worker dispatch without pairing signals across processes."
  @spec signal(map(), atom(), map()) :: map()
  def signal(config, phase, meta) do
    %{
      kind: "job.signal",
      links: Context.unlinked(),
      run: handle(config.jobs.key, meta[:run_id]),
      attrs: number(%{"signal" => Atom.to_string(phase)}, "task_index", meta[:task_index], 0),
      flags: []
    }
  end

  defp label(%{label: :notification_deliver}), do: {"DeliverJob", []}
  defp label(_), do: {"other", ["redacted"]}

  defp outcome(:ok), do: "ok"
  defp outcome(result) when result in [:error, :exception, :throw, :exit], do: "error"
  defp outcome(_), do: "unknown"

  defp number(attrs, field, n, minimum) when is_integer(n) and n >= minimum and n <= @max,
    do: Map.put(attrs, field, n)

  defp number(attrs, _, _, _), do: attrs

  defp handle(key, value) when byte_size(value) in [16, 36] do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} ->
        <<prefix::binary-size(16), _::binary>> = :crypto.mac(:hmac, :sha256, key, uuid)
        "run_" <> Base.encode16(prefix, case: :lower)

      :error ->
        nil
    end
  end

  defp handle(_, _), do: nil
end

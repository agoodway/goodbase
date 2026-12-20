defmodule GoodBase.Runtime.Verification.Sample do
  @moduledoc """
  Local, single-trial verification export. The caller owns the remaining run
  allowance and the oracle. Observation and diagnostic facts share one read.
  """

  alias GoodBase.Runtime.Observation
  alias GoodBase.Runtime.Observation.Revision
  alias GoodBase.Runtime.Verification.Sample.{Evidence, Projection}

  @operation "verify.sample"
  @required MapSet.new(~w(verification.v1 observation.v1))

  @doc "The verification feature's only live call."
  @spec operations() :: [String.t()]
  def operations, do: [@operation]

  @doc "Accepts a complete trial selector with a bounded remaining scan allowance."
  @spec normalize(term(), term()) :: {:ok, map()} | {:error, :invalid_request}
  def normalize(
        @operation,
        %{
          "root" => %{"view" => view, "event" => event} = root,
          "observation_id" => id,
          "epoch" => epoch,
          "scan_limit" => limit
        } = params
      )
      when map_size(params) == 4 and map_size(root) == 2 and limit in 1..10_000 do
    if Projection.observation?(id, epoch) and Projection.label?(view) and Projection.label?(event),
      do: {:ok, params},
      else: {:error, :invalid_request}
  end

  def normalize(_, _), do: {:error, :invalid_request}

  @doc "Checks the complete public sample before encoding."
  @spec valid?(term(), term()) :: boolean()
  def valid?(@operation, data), do: Projection.valid?(data)
  def valid?(_, _), do: false

  @doc "Pins the selected local generation and rechecks the sealed revision before release."
  @spec handle(map(), String.t(), map()) :: {:ok, map(), [map()]} | {:error, atom()}
  def handle(ctx, operation, params) do
    with :ok <- authorize(ctx),
         {:ok, params} <- normalize(operation, params),
         {:ok, cut_ctx} <- context(ctx),
         :ok <- pin(ctx.identity, cut_ctx, params) do
      sample(ctx, cut_ctx, params, Map.get(ctx, :reader, Observation.Reader))
    end
  end

  defp authorize(%{profile: :dev_local, principal: p, grants: %MapSet{} = grants} = ctx)
       when p in [:same_uid, :in_vm] do
    cond do
      not MapSet.subset?(@required, grants) -> {:error, :access_denied}
      System.monotonic_time(:millisecond) >= ctx.deadline_ms -> {:error, :timeout}
      true -> :ok
    end
  end

  defp authorize(_), do: {:error, :access_denied}

  defp context(ctx) do
    case Map.get(ctx, :observation_context, Observation) do
      fun when is_function(fun, 1) -> fun.(ctx)
      mod -> mod.context(ctx)
    end
  end

  defp pin(identity, context, params) do
    cond do
      context.runtime_id != identity.runtime_id ->
        {:error, :identity_mismatch}

      Map.get(context, :worktree_id, identity.worktree_id) != identity.worktree_id ->
        {:error, :identity_mismatch}

      context.epoch != params["epoch"] ->
        {:error, :recorder_restarted}

      true ->
        :ok
    end
  end

  defp sample(ctx, cut_ctx, params, reader) do
    id = params["observation_id"]
    limit = params["scan_limit"]

    with {:ok, read} <- reader.read(cut_ctx, id, nil, limit),
         :ok <- verify_read(read, ctx.identity, params),
         {:ok, data} <- Evidence.reduce(ctx, read, params["root"]),
         :ok <- reader.check(cut_ctx, read.revision),
         :ok <- authorize(ctx),
         true <- valid?(@operation, data) do
      {:ok, data, Projection.gaps(data)}
    else
      {:error, code} when is_atom(code) -> {:error, code}
      _ -> {:error, :invalid_projection}
    end
  end

  defp verify_read(
         %{revision: %Revision{cut: cut}, rows: rows, examined: n, scan_limit: capped},
         identity,
         params
       )
       when is_boolean(capped) and n in 0..10_000 and length(rows) <= n do
    with :ok <- pin(identity, cut, params) do
      cond do
        cut.observation_id != params["observation_id"] -> {:error, :snapshot_changed}
        cut.state != :sealed -> {:error, :observation_open}
        n > params["scan_limit"] -> {:error, :invalid_projection}
        true -> :ok
      end
    end
  end

  defp verify_read(_, _, _), do: {:error, :invalid_projection}
end

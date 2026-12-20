defmodule GoodBase.Runtime.Observation do
  @moduledoc "Local observation handler and authorized adapter to the recorder epoch."

  alias GoodBase.Runtime.Local
  alias GoodBase.Runtime.Observation.{CutContract, Cuts, Emitter, Views}
  alias GoodBase.Runtime.Observation.Recorder.{Output, Params, Service, Validator}

  @operations ~w(observe.status observe.start observe.get observe.stop observe.events observe.recent)

  @doc "Insert into the enabled Generation observation slot, after Identity."
  @spec children(keyword()) :: list()
  def children(opts \\ []), do: if(Local.build?(), do: Service.children(opts), else: [])

  @doc "Lists the observation operations accepted by the local dispatcher."
  @spec operations() :: [binary()]
  def operations, do: @operations

  @doc "Validates request parameters and fills in defaults for the selected operation."
  @spec normalize(term(), term()) :: {:ok, map()} | {:error, atom()}
  defdelegate normalize(operation, params), to: Params

  @doc "Checks the public response data against the schema for the requested operation."
  @spec valid?(term(), term()) :: boolean()
  defdelegate valid?(operation, data), to: Validator

  @doc "Convert a dispatch deadline to recorder time and bind the admitted principal."
  @spec context(term()) :: {:ok, CutContract.context()} | {:error, atom()}
  def context(ctx) do
    with {:ok, cut, _} <- authorize(ctx) do
      {:ok, Map.put(cut, :equality, MapSet.member?(ctx.grants, "diagnostics.v1"))}
    end
  end

  defp authorize(%{
         profile: :dev_local,
         principal: caller,
         grants: %MapSet{} = grants,
         identity: %{runtime_id: runtime},
         deadline_ms: deadline
       })
       when caller in [:in_vm, :same_uid] and is_integer(deadline) do
    with true <- MapSet.member?(grants, "observation.v1") and Local.build?(),
         {:ok, service} <- Service.current() do
      cond do
        runtime != service.runtime_id ->
          {:error, :stale_instance}

        deadline <= System.monotonic_time(:millisecond) ->
          {:error, :timeout}

        true ->
          cut = %{
            runtime_id: runtime,
            epoch: service.epoch,
            principal: Atom.to_string(caller),
            deadline_us:
              deadline * 1000 - System.convert_time_unit(service.origin, :native, :microsecond)
          }

          {:ok, cut, service}
      end
    else
      false -> {:error, :access_denied}
      error -> error
    end
  end

  defp authorize(_), do: {:error, :access_denied}

  @doc "Authorizes and runs a local observation request, returning public data and any gaps."
  @spec handle(map(), binary(), map()) :: {:ok, map(), [map()]} | {:error, atom()}
  def handle(ctx, operation, params) do
    with {:ok, cut, service} <- authorize(ctx),
         {:ok, p} <- normalize(operation, params),
         {:ok, result} <- run(operation, cut, p, service) do
      Output.render(operation, result, p)
    else
      {:error, {:snapshot_evicted, _}} -> {:error, :snapshot_evicted}
      {:error, :not_due} -> {:error, :unavailable}
      error -> error
    end
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :recorder_restarted}
  end

  defp run("observe.status", ctx, _, service) do
    health = Emitter.health()

    with %{bindings: _} = views <- Views.status(service.views),
         {:ok, point} <- Cuts.status(ctx) do
      {:ok, {point, views, health, service}}
    end
  end

  defp run("observe.start", ctx, p, service) do
    opts = %{
      ttl_ms: p["ttl_ms"],
      grace_ms: p["grace_ms"],
      retry_digest: p["key"] && :crypto.hash(:sha256, p["key"])
    }

    if p["window"] do
      Cuts.open(ctx, Map.put(opts, :selector, :window))
    else
      Views.arm(
        service.views,
        ctx,
        p["tab"],
        Map.merge(opts, %{view: p["view"], event: p["event"]})
      )
    end
  end

  defp run("observe.get", ctx, p, _), do: Cuts.get(ctx, p["observation_id"])
  defp run("observe.stop", ctx, p, _), do: Cuts.stop(ctx, p["observation_id"])

  defp run("observe.events", ctx, p, _),
    do: Cuts.events(ctx, p["observation_id"], Params.query(p))

  defp run("observe.recent", ctx, p, _), do: Cuts.recent(ctx, p["since_ms"], Params.query(p))
end

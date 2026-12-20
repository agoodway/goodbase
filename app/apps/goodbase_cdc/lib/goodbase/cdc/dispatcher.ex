defmodule GoodBase.CDC.Dispatcher do
  @moduledoc false
  import GoodBase.CDC
  alias GoodBase.CDC.Manifest
  alias GoodBase.Repo

  @next """
  SELECT w.id,w.attempts,w.destination,w.adapter,w.route,w.fields,w.account_id::text,c.metadata
  FROM cdc_work w JOIN cdc_changes c USING(stream,lsn,ordinal)
  WHERE w.state='pending' AND w.due<=now() AND (w.destination,w.adapter) IN (SELECT * FROM unnest($1::text[],$2::text[]))
    AND (w.ordering_key IS NULL OR NOT EXISTS (
      SELECT FROM cdc_work h WHERE h.stream=w.stream AND h.destination=w.destination
      AND h.account_id=w.account_id AND h.ordering_key=w.ordering_key AND h.finished_at IS NULL
      AND (h.lsn,h.ordinal)<(w.lsn,w.ordinal)))
  ORDER BY w.due,w.id LIMIT 1 FOR UPDATE OF w SKIP LOCKED
  """

  @doc "Locks and dispatches at most one eligible work item."
  def once(opts \\ config()) do
    adapters =
      for {id, mod} <- opts[:destinations],
          Code.ensure_loaded?(mod),
          function_exported?(mod, :deliver, 2),
          into: %{},
          do: {to_string(id), mod}

    case Repo.transaction(
           fn ->
             next(adapters, opts)
           end,
           log: false
         ) do
      {:ok, result} -> result
      {:error, {id, n, status}} -> retry(id, n, status, opts)
      {:error, _} -> :failed
    end
  end

  defp next(adapters, opts) do
    case query(@next, [Map.keys(adapters), Map.values(adapters) |> Enum.map(&to_string/1)]).rows do
      [] -> :idle
      [work] -> accept(work, adapters, opts)
    end
  end

  defp accept([id, n, dest, name, route, fields, account, meta], adapters, opts) do
    module = adapters[dest]
    change = Map.merge(meta, %{"fields" => fields, "account_id" => account})

    result =
      cond do
        to_string(module) != name ->
          {:reject, :adapter_changed}

        Manifest.invalidation?(module) and
            not current_route?(opts, dest, meta, route) ->
          :hold

        true ->
          invoke(module, change, route)
      end

    settle(result, id, n)
  end

  defp settle(result, id, n) do
    case result do
      :hold ->
        query("UPDATE cdc_work SET due=now()+interval '1 minute' WHERE id=$1", [id])
        :held

      :ok ->
        finish(id, nil)

      {:ok, ref} when is_binary(ref) ->
        finish(id, ref)

      {:reject, code} when is_atom(code) ->
        Repo.rollback({id, n, to_string(code)})

      _ ->
        Repo.rollback({id, n, nil})
    end
  end

  defp current_route?(opts, dest, meta, route) do
    operations = opts[:tables][meta["table"]][:operations] || []

    opts[:stream] == meta["stream"] and
      Enum.any?(operations, fn {op, rule} ->
        to_string(op) == meta["operation"] and
          Enum.any?(rule[:routes], fn {id, settings} ->
            to_string(id) == dest and Manifest.public(settings) == route
          end)
      end)
  end

  defp invoke(module, change, route) do
    module.deliver(change, route)
  rescue
    _ -> {:error, :failed}
  catch
    _, _ -> {:error, :failed}
  end

  defp finish(id, ref) do
    1 =
      query("UPDATE cdc_work SET state='complete',finished_at=now(),result=$2 WHERE id=$1", [
        id,
        ref
      ]).num_rows

    :complete
  end

  defp retry(id, n, status, opts) do
    terminal = status != nil or n + 1 >= Keyword.get(opts, :attempts, 10)

    delay =
      min(
        Keyword.get(opts, :retry_cap, 900),
        Keyword.get(opts, :retry_base, 5) * 2 ** min(n, 20) * (1 + :rand.uniform() / 4)
      )

    query(
      """
      UPDATE cdc_work SET attempts=attempts+1,state=$3,failure=$4,due=now()+$5::float8*interval '1 second'
      WHERE id=$1 AND attempts=$2 AND state='pending'
      """,
      [id, n, if(terminal, do: "quarantined", else: "pending"), status || "transient", delay / 1]
    )

    :failed
  end

  @doc "Removes settled projections after the retention period in hours."
  def purge(hours) do
    query(
      """
      DELETE FROM cdc_changes WHERE (stream,lsn,ordinal) IN (
        SELECT c.stream,c.lsn,c.ordinal FROM cdc_changes c WHERE NOT EXISTS (
        SELECT FROM cdc_work w WHERE (w.stream,w.lsn,w.ordinal)=(c.stream,c.lsn,c.ordinal)
        AND (w.finished_at IS NULL OR w.finished_at>now()-$1::int*interval '1 hour')) LIMIT 1000 FOR UPDATE OF c SKIP LOCKED)
      """,
      [hours]
    )
  end
end

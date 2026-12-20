defmodule GoodBase.Runtime.History.Debug do
  @moduledoc """
  Read-only, bounded keyset traversal of debug log metadata. No query selects
  the private payload. Late inserts below the cursor can appear on later pages.
  """

  import Ecto.Query
  alias GoodBase.{DebugLog, Repo}
  alias GoodBase.DebugLog.{Entry, Writer}
  alias GoodBase.Runtime.History.{Cursor, Projection, Store}

  @typep result :: {:ok, map()} | {:error, atom()}
  @batch 20
  @budget 56 * 1024

  @doc "Report read availability independently of the writer."
  @spec status(integer()) :: result()
  def status(deadline \\ now() + 750) do
    query =
      from(e in Entry, order_by: [asc: e.occurred_at, asc: e.id], limit: 1, select: e.occurred_at)

    result = fetch(query, min(deadline - 5, now() + 200))

    oldest =
      case result do
        {:ok, [at]} -> DateTime.to_iso8601(at)
        _ -> nil
      end

    source = %{
      "source" => "debug",
      "available" => match?({:ok, _}, result),
      "writer_enabled" => is_pid(Process.whereis(Writer)),
      "events" => DebugLog.events(),
      "oldest_at" => oldest,
      "dropped" => nil,
      "overwritten" => nil,
      "evicted" => nil
    }

    {:ok, %{"sources" => [source]}}
  end

  @doc "Read one projected record by its public debug handle."
  @spec get(String.t(), integer()) :: result()
  def get("d_" <> id, deadline) do
    query = where(projection(), [e], e.id == ^id)

    case fetch(query, deadline) do
      {:ok, [row]} -> {:ok, %{"source" => "debug", "record" => project(row)}}
      {:ok, []} -> {:error, :not_found}
      error -> error
    end
  end

  @doc "Seek chronologically adjacent entries on either side of the anchor."
  @spec context(String.t(), non_neg_integer(), non_neg_integer(), integer()) :: result()
  def context(id, b, a, deadline) do
    with {:ok, %{"record" => anchor}} <- get(id, deadline),
         pos = position(anchor),
         {:ok, before_rows} <- neighbors(pos, :desc, b, deadline),
         {:ok, after_rows} <- neighbors(pos, :asc, a, deadline) do
      gaps =
        for {count, requested, gap} <- [
              {length(before_rows), b, "before_missing"},
              {length(after_rows), a, "after_missing"}
            ],
            count < requested,
            do: gap

      {:ok,
       %{
         "source" => "debug",
         "anchor" => anchor,
         "before" => Enum.reverse(before_rows),
         "after" => after_rows,
         "before_count" => length(before_rows),
         "after_count" => length(after_rows),
         "coverage" => coverage(gaps)
       }}
    end
  end

  defp neighbors(_, _, 0, _), do: {:ok, []}

  defp neighbors(pos, direction, n, deadline) do
    query = projection() |> seek(pos, direction) |> sorted(direction) |> limit(^n)
    with {:ok, rows} <- fetch(query, deadline), do: {:ok, Enum.map(rows, &project/1)}
  end

  @doc "Read up to twenty metadata rows at a time under one deadline."
  @spec page(map(), integer()) :: result()
  def page(params, deadline) do
    limit = Map.get(params, "limit", 20)
    filters = Map.drop(params, ~w(cursor source limit))
    digest = :crypto.hash(:sha256, :erlang.term_to_binary(filters, [:deterministic]))
    key = Store.key()

    binding = %{
      "source" => "debug",
      "limit" => limit,
      "runtime_id" => Store.generation(),
      "version" => 1,
      "filter_digest" => Base.encode16(digest, case: :lower)
    }

    with {:ok, pos} <- resume(params["cursor"], binding, key) do
      query = Enum.reduce(filters, sorted(projection(), :desc), &filter/2)
      collect(%{query: query, deadline: deadline, key: key}, pos, [], limit, @budget)
    end
  end

  defp resume(nil, binding, _), do: {:ok, binding}

  defp resume(token, binding, key) do
    with {:ok, pos} <- Cursor.decode(token, key),
         true <- Map.drop(pos, ~w(upper last)) == binding do
      {:ok, pos}
    else
      false -> {:error, :invalid_cursor}
      error -> error
    end
  end

  defp collect(ctx, pos, rows, left, budget) do
    n = min(left, @batch)
    query = ctx.query |> seek(pos["last"], :desc) |> limit(^n)

    with {:ok, batch} <- fetch(query, ctx.deadline) do
      {records, next, bytes} = consume(batch, rows, pos, budget)

      cond do
        bytes < 0 -> finish(records, Cursor.encode(next, ctx.key), ["byte_limit"])
        length(batch) < n -> finish(records, nil, [])
        left == n -> finish(records, Cursor.encode(next, ctx.key), [])
        true -> collect(ctx, next, records, left - n, bytes)
      end
    end
  end

  defp consume([], rows, pos, bytes), do: {rows, pos, bytes}

  defp consume([row | tail], rows, pos, bytes) do
    record = project(row)
    remaining = bytes - byte_size(Jason.encode!(record)) - 1

    if remaining < 0 do
      {rows, pos, remaining}
    else
      point = position(record)
      next = pos |> Map.put_new("upper", point) |> Map.put("last", point)
      consume(tail, [record | rows], next, remaining)
    end
  end

  defp finish(rows, cursor, gaps) do
    {:ok,
     %{
       "source" => "debug",
       "records" => Enum.reverse(rows),
       "next_cursor" => cursor,
       "coverage" => coverage(gaps)
     }}
  end

  defp coverage(gaps),
    do: %{
      "partial" => gaps != [],
      "gaps" => gaps,
      "dropped" => nil,
      "overwritten" => nil,
      "evicted" => nil
    }

  defp position(%{"at" => at, "id" => "d_" <> id}), do: [at, id]
  defp seek(query, nil, _), do: query

  defp seek(query, [at, id], :desc),
    do: where(query, [e], {e.occurred_at, e.id} < {^datetime(at), ^id})

  defp seek(query, [at, id], :asc),
    do: where(query, [e], {e.occurred_at, e.id} > {^datetime(at), ^id})

  defp sorted(query, direction),
    do: order_by(query, [e], [{^direction, e.occurred_at}, {^direction, e.id}])

  defp filter({"event", v}, q), do: where(q, [e], e.event == ^v)
  defp filter({"level", v}, q), do: where(q, [e], e.level == ^v)
  defp filter({"account_id", v}, q), do: where(q, [e], e.account_id == ^v)
  defp filter({"correlation_id", v}, q), do: where(q, [e], e.correlation_id == ^v)
  defp filter({"since", v}, q), do: where(q, [e], e.occurred_at >= ^datetime(v))
  defp filter({"until", v}, q), do: where(q, [e], e.occurred_at <= ^datetime(v))

  defp datetime(value) do
    {:ok, at, 0} = DateTime.from_iso8601(value)
    at
  end

  defp projection do
    from(e in Entry,
      select: %{
        id: e.id,
        occurred_at: e.occurred_at,
        event:
          fragment(
            "CASE WHEN ? ~ '^[A-Za-z0-9_.:-]{1,128}$' THEN ? ELSE 'unknown' END",
            e.event,
            e.event
          ),
        level:
          fragment(
            "CASE WHEN ? IN ('debug','info','warning','error') THEN ? END",
            e.level,
            e.level
          ),
        correlation:
          fragment(
            "CASE WHEN ? ~ '^[A-Za-z0-9_-]{1,128}$' THEN ? END",
            e.correlation_id,
            e.correlation_id
          )
      }
    )
  end

  defp project(row) do
    %{
      "id" => "d_" <> row.id,
      "at" => DateTime.to_iso8601(row.occurred_at),
      "source" => "debug",
      "event" => row.event,
      "level" => row.level,
      "message" => nil,
      "correlation_id" => Projection.correlation(row.correlation),
      "fields" => %{},
      "truncated" => false
    }
  end

  defp fetch(query, deadline) do
    remaining = deadline - now()

    if remaining <= 0 do
      {:error, :timeout}
    else
      {:ok,
       Repo.all(query,
         log: false,
         telemetry_event: nil,
         timeout: remaining,
         pool_timeout: remaining,
         deadline: deadline
       )}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp now, do: System.monotonic_time(:millisecond)
end

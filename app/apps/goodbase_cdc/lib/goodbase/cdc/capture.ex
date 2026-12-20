defmodule GoodBase.CDC.Capture do
  @moduledoc false
  import GoodBase.CDC
  alias GoodBase.CDC.{Change, Manifest, Reader, Triggers}
  alias GoodBase.Repo
  require Logger

  @doc "Holds the synchronous WalEx connection hook until the registered source is safe."
  def process_connect(%{reconnect?: false}), do: :ok

  def process_connect(info) do
    retry =
      try do
        Reader.verify_login!(
          WalEx.Config.get_configs(GoodBase.CDC, [
            :hostname,
            :port,
            :database,
            :username,
            :password,
            :ssl
          ])
        )

        Manifest.verify!(snapshot())
        false
      rescue
        _ -> true
      catch
        _, _ -> true
      end

    if retry do
      signal(:reader_unavailable, %{count: 1})
      Logger.error("CDC source verification failed")
      Process.sleep(5000)
      process_connect(info)
    end
  end

  defp snapshot, do: Agent.get(__MODULE__, & &1)

  @doc "Accepts a complete WalEx transaction synchronously or raises to force replay."
  def process_all(%WalEx.Changes.Transaction{changes: []}), do: :ok
  def process_all(tx), do: capture(tx, snapshot())

  @doc "Persists an entire commit, or verifies the receipt of a previous handoff."
  def capture(tx, opts) do
    rows = Enum.sort_by(tx.changes, & &1.change_index)
    [first | _] = rows
    lsn = position(first.lsn)
    count = length(rows)
    true = count <= Keyword.get(opts, :max_changes, 100_000)
    %DateTime{utc_offset: 0, std_offset: 0} = tx.commit_timestamp

    shape =
      for {row, index} <- Enum.with_index(rows) do
        true =
          row.change_index == index and row.lsn == first.lsn and
            row.commit_timestamp == tx.commit_timestamp

        {row.schema, row.table, row.type, index}
      end

    hash = digest({tx.commit_timestamp, shape})

    {:ok, result} =
      Repo.transaction(
        fn ->
          query("SET LOCAL synchronous_commit = on")
          source = Manifest.verify!(opts)
          batch(opts, source, lsn, rows, hash)
        end,
        log: false
      )

    result
  rescue
    _ -> failed(tx)
  catch
    _, _ -> failed(tx)
  end

  defp failed(tx) do
    pos =
      case tx do
        %{changes: [%{lsn: {a, b}} | _]} when is_integer(a) and is_integer(b) -> position({a, b})
        _ -> "unknown"
      end

    signal(:failure, %{count: 1})
    Logger.error("CDC handoff failed at #{pos}")
    raise "CDC handoff failed"
  end

  defp position({a, b}) when a in 0..0xFFFFFFFF and b in 0..0xFFFFFFFF,
    do: Integer.to_string(a, 16) <> "/" <> Integer.to_string(b, 16)

  defp batch(opts, source, lsn, rows, hash) do
    args = [opts[:stream], lsn]

    case query(
           "INSERT INTO cdc_receipts(stream,lsn,shape) VALUES ($1,$2::text::pg_lsn,$3) ON CONFLICT DO NOTHING",
           args ++ [hash]
         ).num_rows do
      0 ->
        [[^hash]] =
          query("SELECT shape FROM cdc_receipts WHERE stream=$1 AND lsn=$2::text::pg_lsn", args).rows

        signal(:duplicate, %{count: 1})
        :duplicate

      1 ->
        sizes = Enum.map(rows, &persist(&1, opts, source, lsn))
        excluded = Enum.count(sizes, &is_nil/1)
        bytes = Enum.sum(Enum.reject(sizes, &is_nil/1))
        true = bytes <= Keyword.get(opts, :max_bytes, 100 * 1024 * 1024)

        query(
          "UPDATE cdc_receipts SET excluded=$3 WHERE stream=$1 AND lsn=$2::text::pg_lsn",
          args ++ [excluded]
        )

        if length(rows) > Keyword.get(opts, :warn_changes, 10_000) or
             bytes > Keyword.get(opts, :warn_bytes, 10 * 1024 * 1024),
           do: Logger.warning("Large CDC batch at #{lsn}")

        signal(:batch, %{bytes: bytes, changes: length(rows), excluded: excluded})
        :captured
    end
  end

  defp persist(row, opts, source, lsn) do
    table = row.schema <> "." <> row.table
    relation = Map.fetch!(source["relations"], table)
    expected = for [name, type, _, _, key, _] <- relation["columns"], do: {name, type, key}
    ^expected = Enum.map(row.columns, &{&1.name, &1.type, :key in &1.flags})
    spec = Map.fetch!(opts[:tables], table)
    op = Map.fetch!(%{"UPDATE" => :update, "DELETE" => :delete, "INSERT" => :insert}, row.type)
    old = stringify(Map.get(row, :old_record, %{}))
    data = if op == :delete, do: old, else: stringify(row.record)
    rule = spec[:operations][op]

    if rule do
      account = Change.account(data, spec[:account_column])
      Enum.each(spec[:key], &Change.required(data, &1))

      prior =
        if op == :update and (relation["full"] or old != %{}),
          do: Change.account(old, spec[:account_column]),
          else: account

      transfer = account != prior
      if transfer, do: :transferable = spec[:ownership]

      change = %Change{
        stream: opts[:stream],
        lsn: lsn,
        change_index: row.change_index,
        occurred_at: row.commit_timestamp,
        operation: op,
        table: table,
        account_id: account,
        fields: %{}
      }

      metadata = Map.drop(Change.serialize(change), ["fields", "account_id"])
      args = [opts[:stream], lsn, row.change_index]
      query("INSERT INTO cdc_changes VALUES ($1,$2::text::pg_lsn,$3,$4)", args ++ [metadata])

      if transfer do
        transfer_hints(opts, spec, rule, [prior, account], args)
      else
        ordinary_routes(opts, spec, rule, change, {data, old}, args)
      end
    end
  end

  defp transfer_hints(opts, spec, rule, owners, args) do
    routes =
      Enum.filter(rule[:routes], fn {id, _} ->
        Manifest.invalidation?(opts[:destinations][id])
      end)

    for owner <- owners, reduce: 0 do
      bytes -> bytes + fanout(opts, spec, [routes: routes], owner, {:update, %{}, %{}}, args)
    end
  end

  defp ordinary_routes(opts, spec, rule, change, {data, old}, args) do
    {triggers, routes} =
      Enum.split_with(rule[:routes], fn {id, _} ->
        opts[:destinations][id] == Triggers
      end)

    bytes =
      case triggers do
        [] -> 0
        [{:triggers, route}] -> Triggers.capture(change, route, data, old)
      end

    bytes +
      fanout(opts, spec, [routes: routes], change.account_id, {change.operation, data, old}, args)
  end

  defp fanout(opts, spec, rule, owner, {op, data, old}, args) do
    for {id, route} <- rule[:routes] do
      keys = Manifest.order(route)
      values = Enum.map(keys, &Change.required(data, &1))
      if op == :update and old != %{}, do: ^values = Enum.map(keys, &Change.required(old, &1))
      fields = Change.project(data, route[:fields])
      adapter = opts[:destinations][id]

      query(
        """
        INSERT INTO cdc_work(stream,lsn,ordinal,destination,account_id,adapter,revision,route,fields,ordering_key)
        VALUES ($1,$2::text::pg_lsn,$3,$4,$5::text::uuid,$6,$7,$8,$9,$10)
        """,
        args ++
          [
            to_string(id),
            owner,
            to_string(adapter),
            digest({spec, adapter}),
            Manifest.public(route),
            fields,
            if(keys != [], do: digest(values))
          ]
      )

      byte_size(Jason.encode!(fields))
    end
    |> Enum.sum()
  end

  defp stringify(map), do: Map.new(map, fn {k, v} -> {Atom.to_string(k), v} end)
end

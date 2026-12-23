defmodule GoodBase.CDC.Manifest do
  @moduledoc false
  import GoodBase.CDC
  alias GoodBase.CDC.Triggers.Rules
  @keys ~w(uuid int2 int4 int8 text varchar)
  @types @keys ++ ~w(bool numeric json jsonb date timestamp timestamptz)
  @identifier ~r/\A[a-z_][a-z0-9_]{0,62}\z/

  @doc "Validates the configured adapters, operation allowlists and route projections."
  def routes!(opts) do
    true = is_map(opts[:tables]) and map_size(opts[:tables]) > 0
    Enum.each([opts[:stream], opts[:publication], opts[:slot_name]], &identifier!/1)
    unique!(opts[:destinations])
    Rules.validate!(opts)

    for {_, module} <- opts[:destinations] do
      true = Code.ensure_loaded?(module) and function_exported?(module, :deliver, 2)

      true =
        function_exported?(module, :validate!, 2) and function_exported?(module, :recovery, 0)
    end

    for {table, spec} <- opts[:tables] do
      [schema, name] = String.split(table, ".")
      identifier!(schema)
      identifier!(name)

      source_table!(table, schema, name)

      true = Keyword.get(spec, :ownership, :immutable) in [:immutable, :transferable]
      [_ | _] = spec[:key]
      unique!(spec[:operations])

      for {op, rule} <- spec[:operations] do
        true = op in [:insert, :update, :delete]
        fields!(rule[:fields])
        unique!(rule[:routes])

        validate_routes!(opts, table, op, rule)
      end
    end

    validate_bindings!(opts)
    :ok
  rescue
    _ -> reraise ArgumentError, [message: "invalid CDC manifest, adapter or field projection"], []
  end

  defp source_table!(table, schema, name) do
    false =
      schema in ~w(pgflow pgmq pg_catalog information_schema) or
        (table != Rules.marker() and
           String.starts_with?(
             name,
             ~w(cdc_ webhook_ vault_ pgflow_ pgmq_ audit_ oban_ schema_migrations)
           ))
  end

  defp validate_bindings!(opts) do
    bindings =
      for {_, spec} <- opts[:tables],
          {_, rule} <- spec[:operations],
          {id, route} <- rule[:routes],
          invalidation?(opts[:destinations][id]),
          uniq: true,
          do: {id, public(route)["resource"]}

    true = length(bindings) == map_size(Map.new(bindings))

    true =
      length(bindings) == map_size(Map.new(bindings, fn {id, resource} -> {resource, id} end))
  end

  defp validate_routes!(opts, table, op, rule) do
    for {id, route} <- rule[:routes] do
      identifier!(Atom.to_string(id))
      module = Keyword.fetch!(opts[:destinations], id)
      unique!(route)
      true = module.recovery() in [:manual, :snapshot, :archive]
      fields!(route[:fields])
      [] = route[:fields] -- rule[:fields]

      if invalidation?(module) do
        [] = order(route)
        [] = route[:fields]
      else
        order(route)
      end

      :ok =
        module.validate!(
          %{"stream" => opts[:stream], "table" => table, "operation" => to_string(op)},
          public(route)
        )
    end
  end

  @doc "Whether a destination accepts unordered metadata-only hints for both transfer owners."
  def invalidation?(module) do
    Code.ensure_loaded!(module)
    function_exported?(module, :transfer_invalidation?, 0) and module.transfer_invalidation?()
  end

  @doc "Converts the immutable adapter settings into a JSON map."
  def public(route),
    do: route |> Keyword.delete(:ordering) |> Map.new() |> Jason.encode!() |> Jason.decode!()

  @doc "Returns ordered identity field names, or an empty list for unordered work."
  def order(route) do
    case Keyword.get(route, :ordering, :none) do
      :none -> []
      {:key, [_ | _] = keys} -> Enum.map(keys, &to_string/1)
    end
  end

  defp fields!(fields) do
    true = is_list(fields) and fields == Enum.uniq(fields)
    Enum.each(fields, &identifier!/1)
  end

  defp identifier!(id), do: true = Regex.match?(@identifier, id)

  defp unique!(list) do
    true = list != [] and Keyword.keyword?(list) and list == Enum.uniq_by(list, &elem(&1, 0))
  end

  @doc "Registers the initial slot point once and checks the source fingerprint."
  def register!(opts) do
    routes!(opts)
    {source, point, active} = source!(opts)
    false = active
    Rules.register!(opts, source)

    query(
      "INSERT INTO cdc_streams(stream,source,initial_point) VALUES ($1,$2,$3::text::pg_lsn) ON CONFLICT DO NOTHING",
      [opts[:stream], source, point]
    )

    verify!(opts)
  end

  @doc "Checks the current catalog and slot against the registered generation."
  def verify!(opts) do
    {source, _, _} = source!(opts)

    [[^source]] =
      query(
        "SELECT source FROM cdc_streams WHERE stream=$1 AND NOT EXISTS (SELECT FROM cdc_gaps WHERE stream=$1 AND closed_at IS NULL)",
        [opts[:stream]]
      ).rows

    source
  end

  defp source!(opts) do
    [[cluster, db, slot, point, active, budget]] =
      query(
        """
        SELECT system_identifier::text,current_database(),slot_name,confirmed_flush_lsn::text,active,
               current_setting('max_slot_wal_keep_size')
        FROM pg_control_system(),pg_replication_slots
        WHERE slot_name=$1 AND plugin='pgoutput' AND database=current_database() AND NOT temporary
          AND wal_status IN ('reserved','extended') AND confirmed_flush_lsn IS NOT NULL
          AND current_setting('wal_level')='logical' AND current_setting('server_version_num')::int >= 130000
          AND current_setting('max_wal_senders')::int > 0
        """,
        [opts[:slot_name]]
      ).rows

    true = db == opts[:connection][:database]

    true =
      if Keyword.get(opts, :retention, :bounded) == :bounded,
        do: budget not in ["-1", "0"],
        else:
          opts[:retention] == :unbounded and budget == "-1" and
            is_function(opts[:disk_monitor], 0)

    [[ins, upd, del]] =
      query(
        "SELECT pubinsert,pubupdate,pubdelete FROM pg_publication WHERE pubname=$1 AND NOT puballtables AND NOT pubtruncate",
        [opts[:publication]]
      ).rows

    if query("SELECT to_regclass('pg_catalog.pg_publication_namespace') IS NOT NULL").rows == [
         [true]
       ] do
      [] =
        query(
          "SELECT FROM pg_publication_namespace n JOIN pg_publication p ON p.oid=n.pnpubid WHERE p.pubname=$1",
          [opts[:publication]]
        ).rows
    end

    flags = [insert: ins, update: upd, delete: del]

    tables =
      query(
        """
        SELECT schemaname||'.'||tablename,to_jsonb(p)->>'rowfilter',to_jsonb(p)->'attnames'
        FROM pg_publication_tables p WHERE pubname=$1 ORDER BY 1
        """,
        [opts[:publication]]
      ).rows

    true = length(tables) == map_size(opts[:tables])

    relations =
      Map.new(tables, fn [table, nil, names] ->
        spec = Map.fetch!(opts[:tables], table)
        cols = columns(table)
        [_ | _] = cols
        true = is_nil(names) or names == Enum.map(cols, &hd/1)
        {table, validate!(spec, cols, flags)}
      end)

    {%{
       "cluster" => cluster,
       "database" => db,
       "slot" => slot,
       "publication" => opts[:publication],
       "relations" => relations,
       "flags" => Map.new(flags, fn {k, v} -> {to_string(k), v} end)
     }, point, active}
  end

  defp columns(table) do
    query(
      """
      SELECT a.attname,t.typname,a.attnotnull,c.relreplident::text,
        c.relreplident='f' OR EXISTS(SELECT FROM pg_index i WHERE i.indrelid=c.oid
        AND (CASE WHEN c.relreplident='d' THEN i.indisprimary ELSE i.indisreplident END)
        AND a.attnum=ANY((i.indkey::smallint[])[0:i.indnkeyatts-1])),c.oid::text,a.atttypid::int
      FROM pg_class c JOIN pg_attribute a ON c.oid=a.attrelid JOIN pg_type t ON t.oid=a.atttypid
      WHERE c.oid=to_regclass($1) AND c.relkind='r' AND NOT c.relispartition AND a.attnum>0
        AND NOT a.attisdropped AND a.attgenerated=''
      ORDER BY a.attnum
      """,
      [table]
    ).rows
    |> Enum.map(fn [name, type, required, identity, key, oid, type_id] ->
      ^type = WalEx.OidDatabase.name_for_type_id(type_id)
      [name, type, required, identity, key, oid]
    end)
  end

  defp validate!(spec, cols, flags) do
    types = Map.new(cols, fn [name, type | _] -> {name, type} end)
    identity = for [name, _, _, _, true, _] <- cols, do: name
    full = Enum.at(hd(cols), 3) == "f"
    account = spec[:account_column]
    "uuid" = types[account]
    keys = [account | spec[:key]]
    if flags[:update] or flags[:delete], do: [_ | _] = identity

    if flags[:update] and not full do
      :immutable = Keyword.get(spec, :ownership, :immutable)
      true = account in identity
    end

    check_fields!(spec, flags, types, keys, identity, cols)
    %{"columns" => cols, "full" => full}
  end

  defp check_ordering!(operations) do
    keys = for {_, rule} <- operations, {id, route} <- rule[:routes], do: {id, order(route)}
    true = length(Enum.uniq(keys)) == map_size(Map.new(keys))
  end

  defp check_fields!(spec, flags, types, keys, identity, cols) do
    check_ordering!(spec[:operations])

    for {op, rule} <- spec[:operations] do
      true = flags[op]
      orders = Enum.flat_map(rule[:routes], fn {_, r} -> order(r) end)

      for key <- keys ++ orders do
        true = types[key] in @keys
        [_, _, true | _] = Enum.find(cols, &(hd(&1) == key))
      end

      if flags[:update], do: [] = Enum.uniq(orders) -- identity
      for f <- rule[:fields], do: true = types[f] in @types
      if op == :delete, do: [] = Enum.uniq(keys ++ orders ++ rule[:fields]) -- identity
    end
  end
end

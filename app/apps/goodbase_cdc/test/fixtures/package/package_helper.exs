defmodule CDCPackage do
  @moduledoc false
  @compile {:no_warn_undefined, GoodBase.Realtime.Application}
  import GoodBase.CDC, only: [query: 1, query: 2]
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{CDC, Plugins, Repo, Workloads}
  alias GoodBase.CDC.Triggers
  alias GoodBase.CDC.Triggers.{ActionJob, Dispatch}
  alias GoodBase.Plugins.Runtime

  def observe(profile, keys) do
    defaults = Application.fetch_env!(:goodbase_cdc, CDC)

    opts =
      case profile do
        "minimal" -> defaults
        "override_false" -> Keyword.put(defaults, :reader, false)
        _ -> [enabled: true, reader: false]
      end

    Application.put_env(:goodbase_cdc, CDC, opts)
    selector = if profile == "override_false", do: "none", else: "goodbase_cdc"
    selected = Workloads.select!(keys, selector)
    Workloads.commit!(selected)
    peer = if profile == "peer_present", do: start_peer()

    try do
      config = CDC.config()
      producer = GoodBase.PgFlow.runtime_opts()

      jobs =
        Enum.filter(
          producer[:jobs] ++ producer[:flows],
          &(Application.get_application(&1) == :goodbase_cdc)
        )

      [] = GoodBase.PgFlow.children()

      checks = %{
        enabled: config[:enabled],
        reader: Keyword.get(config, :reader, true),
        invalid_manifest: failure(fn -> CDC.Manifest.routes!([]) end),
        invalid_selector: failure(fn -> Workloads.select!(keys, "goodbase_cdc:missing") end),
        dispatch: length(Dispatch.children(destinations: [triggers: Triggers])),
        action_job: ActionJob in producer[:jobs],
        producer: Enum.map_join(jobs, ",", & &1.__pgflow_slug__()),
        startup: "validated",
        peer: is_pid(Process.whereis(GoodBase.Realtime.Limits))
      }

      {Enum.map(selected, &to_string/1), [], checks}
    after
      if peer, do: Supervisor.stop(peer)
      Application.put_env(:goodbase_cdc, CDC, defaults)
    end
  end

  defp start_peer do
    Code.require_file("apps/goodbase_realtime/lib/limits.ex")
    Code.require_file("apps/goodbase_realtime/lib/realtime.ex")
    {:ok, pid} = GoodBase.Realtime.Application.start(:normal, [])
    pid
  end

  defp failure(fun) do
    fun.()
    raise "invalid input accepted"
  rescue
    error in ArgumentError -> inspect(error.__struct__)
  end

  def cdc_schema, do: %{"id" => :integer}
  def cdc_authorized?(_, _), do: false
  def validate(__MODULE__, %{"id" => :integer}, []), do: :ok
  def run(_, _, _), do: raise("unexpected action")
  def recovery, do: :manual
  def validate!(_, _), do: :ok

  def deliver(%{"fields" => %{"id" => id}}, _) do
    query("INSERT INTO package_sink VALUES ($1)", [id])
    :ok
  end

  def exercise(keys) do
    :ok = Sandbox.mode(Repo, :auto)
    slot = "orders_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    query("CREATE TABLE package_sink(id integer)")

    query(
      "CREATE TABLE orders(account_id uuid NOT NULL,id int NOT NULL,PRIMARY KEY(account_id,id))"
    )

    query(
      "CREATE PUBLICATION #{slot} FOR TABLE orders,cdc_trigger_markers WITH (publish='insert')"
    )

    query("SELECT pg_create_logical_replication_slot($1,'pgoutput')", [slot])

    try do
      configure(slot)
      exercise_nodes(keys, slot)
    after
      :ok = Runtime.reconcile(Runtime, %{Plugins.catalog() | selected_workloads: MapSet.new()})
      wait(fn -> inactive?(slot) end)
      query("SELECT pg_drop_replication_slot($1)", [slot])
    end
  end

  defp configure(slot) do
    permissions = Application.get_env(:goodbase, :extra_permission_features, [])

    Application.put_env(
      :goodbase,
      :extra_permission_features,
      Keyword.put(permissions, :cdc, CDC.Permissions)
    )

    rule = [
      version: 1,
      table: "public.orders",
      operations: [:insert],
      target: {:action, __MODULE__},
      permission: "cdc:view",
      input: %{"id" => {:after, "id"}},
      writes: []
    ]

    Application.put_env(:goodbase_cdc, Triggers,
      enabled: true,
      mode: :live,
      paused: true,
      rules: [orders: rule],
      action_adapter: __MODULE__
    )

    marker = [
      account_column: "account_id",
      key: ["id"],
      operations: [insert: [fields: ["id"], routes: [triggers: [fields: ["id"]]]]]
    ]

    product = put_in(marker, [:operations, :insert, :routes, :sink], fields: ["id"])

    connection = [
      hostname: "localhost",
      port: Repo.config()[:port],
      database: Repo.config()[:database],
      username: "cdc_reader",
      password: System.fetch_env!("GB_REPLICATION_PASSWORD"),
      ssl: [verify: :verify_peer, cacertfile: System.fetch_env!("CDC_TEST_CA")]
    ]

    Application.put_env(:goodbase_cdc, CDC,
      enabled: true,
      stream: slot,
      publication: slot,
      slot_name: slot,
      connection: connection,
      destinations: [triggers: Triggers, sink: __MODULE__],
      tables: %{"public.orders" => product, Triggers.Rules.marker() => marker}
    )

    CDC.Manifest.register!(CDC.config())
  end

  defp exercise_nodes(keys, slot) do
    select(keys, "none")
    [] = GoodBase.PgFlow.children()
    false = Dispatch.live?()
    Application.put_env(:goodbase, :extra_pgflow_jobs, cdc_actions: ActionJob)
    select(keys, "goodbase:pgflow")
    [{PgFlow, opts}] = GoodBase.PgFlow.children()
    true = ActionJob in opts[:jobs]
    true = ActionJob in GoodBase.PgFlow.runtime_opts()[:jobs]
    true = Dispatch.live?()
    nil = Process.whereis(CDC.Reader)
    true = inactive?(slot)

    for id <- 1..3 do
      if id > 1, do: insert(id)
      select(keys, "goodbase_cdc")
      [] = GoodBase.PgFlow.children()
      true = ActionJob in GoodBase.PgFlow.runtime_opts()[:jobs]
      true = Dispatch.live?()
      check_children()
      if id == 1, do: insert(id)
      wait(fn -> captured?(slot, id) end)

      if id == 1, do: crash_reader(slot)

      select(keys, "none")
      nil = Process.whereis(CDC.Reader)
      wait(fn -> inactive?(slot) end)
    end

    [[1], [2], [3]] = query("SELECT id FROM package_sink ORDER BY id").rows
    IO.puts("CDC verified three committed deliveries across two restarts and reader recovery")
  end

  defp crash_reader(slot) do
    reader = Process.whereis(CDC.Reader)
    Process.exit(reader, :kill)

    wait(fn ->
      replacement = Process.whereis(CDC.Reader)

      is_pid(replacement) and replacement != reader and is_pid(:sys.get_state(replacement)) and
        not inactive?(slot)
    end)

    check_children()
  end

  defp check_children do
    children = Supervisor.which_children(CDC.Supervisor)
    4 = length(children)

    for mod <- [CDC.Reader, CDC.Poller, CDC.Monitor, Dispatch] do
      {^mod, pid, _, _} = List.keyfind(children, mod, 0)
      true = Process.alive?(pid)
    end
  end

  defp select(keys, token) do
    selected = Workloads.select!(keys, token)
    Workloads.commit!(selected)
    :ok = Runtime.reconcile(Runtime, %{Plugins.catalog() | selected_workloads: selected})
  end

  defp insert(id), do: query("INSERT INTO orders VALUES (gen_random_uuid(), $1)", [id])

  defp inactive?(slot),
    do:
      query("SELECT active FROM pg_replication_slots WHERE slot_name=$1", [slot]).rows == [
        [false]
      ]

  defp captured?(slot, n) do
    query(
      """
      SELECT count(*),max(lsn) <= (SELECT confirmed_flush_lsn FROM pg_replication_slots WHERE slot_name=$1),
        (SELECT count(*) FROM package_sink) FROM cdc_receipts WHERE stream=$1
      """,
      [slot]
    ).rows == [[n, true, n]]
  end

  defp wait(fun, attempts \\ 300)
  defp wait(fun, 0), do: true = fun.()

  defp wait(fun, n) do
    unless fun.() do
      Process.sleep(100)
      wait(fun, n - 1)
    end
  end
end

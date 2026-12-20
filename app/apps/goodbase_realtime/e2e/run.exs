:test = Mix.env()
true = Node.alive?()
true = System.fetch_env!("RT_TEST_DB") == GoodBase.Repo.config()[:database]

unless Code.ensure_loaded?(GoodBase.CDC) do
  raise "goodbase_realtime e2e/run.exs requires the goodbase-plugin-cdc plugin (:goodbase_cdc) to be installed"
end

ExUnit.start()

defmodule RealtimeBrowser do
  use ExUnit.Case
  import GoodBase.AccountsFixtures
  import GoodBaseWeb.OauthFlow
  import GoodBase.CDC, only: [query: 1, query: 2]
  alias GoodBase.{Accounts, Authorization, CDC, Oauth, Realtime, Repo}
  alias GoodBaseWeb.Endpoint

  def init(opts), do: opts

  def call(%{request_path: "/"} = conn, _),
    do:
      Plug.Conn.send_resp(
        Plug.Conn.put_resp_content_type(conn, "text/html"),
        200,
        "<body></body>"
      )

  def call(%{path_info: ["visible", id]} = conn, table) do
    conn = GoodBaseWeb.Plugs.ApiAuth.call(conn, :require_api_auth)

    with %{current_oauth_token: %{scopes: scopes}, current_scope: scope} <- conn.assigns,
         true <- "api:read" in scopes,
         {:ok, scoped} <- Authorization.load_scope(scope, Accounts.get_account(id)),
         {:ok, _} <- Authorization.authorize(scoped, "members:view") do
      [[n]] =
        query("SELECT count(*) FROM #{table} WHERE account_id=$1::text::uuid AND visible", [id]).rows

      Phoenix.Controller.json(conn, n)
    else
      _ -> if conn.halted, do: conn, else: Plug.Conn.send_resp(conn, 403, "")
    end
  end

  def call(conn, _), do: Endpoint.call(conn, Endpoint.init([]))

  defp dispatch(peer, opts, tries \\ 100)
  defp dispatch(_, _, 0), do: flunk("missing work")

  defp dispatch(peer, opts, tries) do
    case :peer.call(peer, CDC.Dispatcher, :once, [opts]) do
      :idle ->
        Process.sleep(50)
        dispatch(peer, opts, tries - 1)

      :complete ->
        :ok
    end
  end

  defp await_browser(port, message, timeout) do
    receive do
      {^port, ^message} -> :ok
      {^port, {:exit_status, code}} -> flunk("browser exited with #{code}")
    after
      timeout -> flunk("browser timed out waiting for #{inspect(message)}")
    end
  end

  @tag timeout: 125_000
  test "SQL through remote dispatch to authenticated filtered views" do
    Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
    :ok = Oauth.Provisioning.provision()
    name = "rt_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    user = user_fixture(%{email: "#{name}@example.com"})

    accounts =
      for i <- 1..2 do
        account = account_fixture(%{name: "Browser #{name} #{i}"})
        account_user_fixture(user, account, :owner)
        Map.take(account, [:slug, :id])
      end

    tokens = api_token_response(user)
    table = "public." <> name

    resources = [
      widgets: [
        permission: "members:view",
        audience: :account,
        sources: [[table: table, stream: name, operations: [:update]]]
      ]
    ]

    Application.put_env(:goodbase_realtime, :resources, resources)
    Application.put_env(:goodbase_web, :api_channels, %{"changes" => Realtime.ChangesChannel})
    port = String.to_integer(System.fetch_env!("RT_HTTP_PORT"))
    origin = "http://127.0.0.1:#{port}"
    Application.put_env(:goodbase_web, :cors_origins, [origin])
    start_supervised!({Bandit, plug: {__MODULE__, table}, ip: {127, 0, 0, 1}, port: port})

    query(
      "CREATE TABLE #{table}(id int primary key, account_id uuid not null,visible boolean not null)"
    )

    query("ALTER TABLE #{table} REPLICA IDENTITY FULL")

    for {a, i} <- Enum.with_index(accounts, 1),
        do: query("INSERT INTO #{table} VALUES($1,$2::text::uuid,false)", [i, a.id])

    query("CREATE PUBLICATION #{name} FOR TABLE #{table} WITH (publish='update')")
    query("SELECT pg_create_logical_replication_slot($1,'pgoutput')", [name])

    on_exit(fn ->
      query("SELECT pg_drop_replication_slot($1)", [name])
      query("DROP PUBLICATION #{name}")
      query("DROP TABLE #{table}")
    end)

    conn = [
      hostname: "localhost",
      port: Repo.config()[:port] || 5432,
      database: Repo.config()[:database],
      username: "cdc_reader",
      password: "unused",
      ssl: [verify: :verify_peer, cacertfile: System.fetch_env!("CDC_TEST_CA")]
    ]

    rule = [fields: [], routes: [live: [fields: [], resource: :widgets]]]

    opts = [
      connection: conn,
      stream: name,
      publication: name,
      slot_name: name,
      destinations: [live: Realtime.CDCDestination],
      tables: %{table => [account_column: "account_id", key: ["id"], operations: [update: rule]]}
    ]

    Application.put_env(:goodbase_cdc, CDC, opts)

    {:ok, peer, node} =
      :peer.start_link(%{
        name: :peer.random_name(),
        connection: :standard_io,
        args: [~c"+S", ~c"2:2", ~c"-pa" | :code.get_path()]
      })

    {:ok, _} = :peer.call(peer, :application, :ensure_all_started, [:elixir])
    :peer.call(peer, Code, :require_file, [Path.join(__DIR__, "peer.exs")])

    :ok =
      :peer.call(peer, RealtimePeer, :boot, [Application.fetch_env!(:goodbase, Repo), resources])

    true = Node.connect(node)
    {:ok, reader} = CDC.Reader.connect!(opts)

    try do
      browser =
        Port.open({:spawn_executable, System.find_executable("node")}, [
          :binary,
          :exit_status,
          {:line, 1024},
          args: [Path.join(__DIR__, "browser.cjs")]
        ])

      Port.command(browser, [
        Jason.encode!(%{origin: origin, tokens: tokens, accounts: accounts}),
        "\n"
      ])

      await_browser(browser, {:data, {:eol, "joined"}}, 15000)
      query("UPDATE #{table} SET visible=true WHERE id=1")
      dispatch(peer, opts)
      await_browser(browser, {:data, {:eol, "offline"}}, 15000)
      query("UPDATE #{table} SET visible=true WHERE id=2")
      dispatch(peer, opts)
      Port.command(browser, "resume\n")
      await_browser(browser, {:data, {:eol, "rejoined"}}, 15000)
      true = Node.disconnect(node)
      query("UPDATE #{table} SET visible=false WHERE id=1")
      dispatch(peer, opts)
      Port.command(browser, "poll\n")
      await_browser(browser, {:data, {:eol, "repaired"}}, 73000)
      [a, _] = accounts

      Application.put_env(
        :goodbase_realtime,
        :resources,
        put_in(resources, [:widgets, :authorize], fn s -> s.account.id != a.id end)
      )

      Realtime.invalidate(a.id, "widgets")
      await_browser(browser, {:exit_status, 0}, 15000)
    after
      Supervisor.stop(reader)
      :peer.stop(peer)
    end
  end
end

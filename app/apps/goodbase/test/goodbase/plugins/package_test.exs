defmodule GoodBase.Plugins.PackageTest do
  use GoodBase.DataCase, async: false
  alias GoodBase.Accounts.Scope
  alias GoodBase.AccountsFixtures
  alias GoodBase.{Hooks, HooksFixtures, Plugins, TestEnv}
  import GoodBase.AuthorizationFixtures
  alias GoodBase.Hooks.{Context, DeliverJob, DeliveryAdapter, Dispatcher, Live}
  alias GoodBase.Hooks.RuleEngine
  alias GoodBase.Plugins.{Activation, Administration, Host, Reconciler}
  alias PgFlow.Schema.Run

  alias GoodBase.HooksFixtures.{
    CommerceSource,
    Contract,
    FakeActivation,
    RecordingDelivery,
    Settings
  }

  alias GoodBase.Plugins.{Catalog, Deployment, History, Schema}

  @fixtures Path.expand("../../fixtures/plugins", __DIR__)
  @id "acme.loyalty"
  @record %{
    activation: :account,
    id: @id,
    app: :acme_loyalty,
    entry: AcmeLoyalty.Plugin,
    adapter: Shop.Adapter,
    grants: ["loyalty.credit"],
    owner: :shop,
    migration: AcmeLoyalty.Migration
  }
  @settings %{
    activation: :account,
    id: "acme.settings",
    app: :acme_settings,
    entry: AcmeSettings.Plugin,
    adapter: Shop.Adapter,
    grants: ["settings.notify"]
  }

  @moduletag :tmp_dir
  @cart "commerce.cart.total"
  @order "commerce.order.completed"
  @compile {:no_warn_undefined, Shop.Adapter}
  defdelegate services(), to: Shop.Adapter
  defdelegate call(event, action, service, data), to: Shop.Adapter

  def extensions do
    %{
      choices: [
        %{"hook" => @cart, "id" => "promo", "version" => Process.get(:promo_version, 1)},
        %{"hook" => @order, "id" => "mark", "version" => 1},
        %{"hook" => @order, "id" => "credit", "version" => 1}
      ]
    }
  end

  def choices do
    total = %{
      type: :integer,
      source: Process.get(:total_source, "total_cents"),
      predicate: true,
      mapping: true,
      durable: true
    }

    order = %{type: :string, source: "order_id", mapping: true, durable: true}

    [
      Map.put(choice(@cart, "promo", :filter, :sync), :fields, %{"total" => total}),
      Map.merge(choice(@order, "mark", :emit, :durable), %{
        permission: "members:view",
        resolver: :loyalty,
        effect: :local_receipt,
        fields: %{"total" => total, "order.id" => order},
        inputs: %{"order_id" => %{type: :string, from: ["order.id"]}}
      }),
      Map.merge(choice(@order, "credit", :emit, :durable), %{
        permission: "members:view",
        resolver: :loyalty,
        effect: :local_receipt,
        fields: %{"total" => total, "order.id" => order},
        inputs: %{
          "order_id" => %{type: :string, from: ["order.id"]},
          "cents" => %{type: :integer, from: ["total"]}
        }
      })
    ]
  end

  defp choice(key, id, kind, mode) do
    handler = %Hooks.Handler{
      key: key,
      id: id,
      kind: kind,
      mode: mode,
      version: 1,
      action_provider: @id,
      capabilities: [{key, {:plugin, @id}, id}]
    }

    %{module: __MODULE__, handler: handler, configure: ["members:view"], inputs: %{}}
  end

  def grant(ctx, _),
    do: {:ok, {:membership, ctx.scope.account_user.id}, ctx.scope.account_user.id}

  def resolve_execution(ref) do
    case Repo.get(GoodBase.Accounts.AccountUser, ref) do
      nil ->
        {:error, :unauthorized}

      m ->
        {:ok,
         %{
           account_id: m.account_id,
           user_id: m.user_id,
           principal: {:membership, ref},
           grant_id: ref,
           generation: 1,
           ceiling: ["members:view"],
           purpose: "credit",
           constraints: %{orders: ["one", "pending"]}
         }}
    end
  end

  def authorize_resource(_, "members:view", %{action: action, inputs: %{"order_id" => id}}, %{
        orders: orders
      })
      when action in ["mark", "credit"] do
    if id in orders, do: :ok, else: {:error, :unauthorized}
  end

  def authorize_resource(_, _, _, _), do: {:error, :unauthorized}

  def execute(_, _, %{"total_cents" => n}), do: {:ok, %{"total_cents" => n - 100}}

  def execute(%{execution: %{}} = scope, %{"order_id" => id, "cents" => cents}, meta) do
    result =
      Repo.query!(
        "INSERT INTO acme_loyalty.awards(account_id,order_id,event_id,effect_key,points) VALUES ($1,$2,$3,$4,$5) ON CONFLICT DO NOTHING",
        [Ecto.UUID.dump!(scope.account.id), id, meta.event_id, meta.effect_key, div(cents, 100)]
      )

    if result.num_rows == 1, do: :ok, else: {:error, :duplicate}
  end

  def execute(%{execution: %{}} = scope, %{"order_id" => id}, _) do
    Repo.query!("INSERT INTO order_marks VALUES ($1,$2) ON CONFLICT DO NOTHING", [
      scope.account.id,
      id
    ])

    :ok
  end

  defp rule(scope, key, kind, action, inputs) do
    doc = %{
      "format" => 1,
      "priority" => 20,
      "hook" => key,
      "hook_version" => 1,
      "when" => %{"field" => "total", "op" => "gte", "value" => 900},
      "then" => %{
        "kind" => kind,
        "key" => action,
        "version" => 1,
        "provider" => @id,
        "inputs" => inputs
      }
    }

    assert {:ok, r} = RuleEngine.create(scope, doc)
    assert {:ok, enabled} = RuleEngine.set_enabled(scope, r.id, 1, true)
    enabled
  end

  defp install_choices(mode \\ :account) do
    provider_mode = if mode == :account, do: :account, else: :installation

    TestEnv.put_env_on_exit(:goodbase, Plugins,
      admitted: [
        %{@record | adapter: __MODULE__, activation: mode},
        %{@settings | activation: provider_mode}
      ]
    )

    TestEnv.put_env_on_exit(:goodbase, Hooks,
      sources: [CommerceSource, Settings],
      rule_providers: [__MODULE__],
      delivery: {DeliveryAdapter, with_effect: &Activation.with_local_effect/3}
    )

    Hooks.validate!()
  end

  test "a mismatched package choice cannot replace the published runtime", %{rt: old} do
    Process.put(:promo_version, 2)
    assert_raise ArgumentError, ~r/incompatible rule choice/, &install_choices/0
    assert Hooks.runtime() == old
  end

  test "an invalid host field projection cannot replace the published runtime", %{rt: old} do
    Process.put(:total_source, "unknown")
    assert_raise ArgumentError, ~r/invalid rule projection/, &install_choices/0
    assert Hooks.runtime() == old
  end

  defp rule_owner(caps) do
    TestEnv.put_env_on_exit(:goodbase, GoodBase.ServiceAccounts, resolvers: [loyalty: __MODULE__])
    :ok = install_choices()
    start_supervised!(Live)
    %{account: account, user: user} = member_with_template_role("owner")
    scope = account_scope_fixture(user, account)
    migrate_loyalty()
    assert {:ok, _} = enable(scope, "acme.settings", ["defaults"], 0)
    assert {:ok, _} = enable(scope, @id, caps, 0)
    scope
  end

  defp complete(ctx, id, total) do
    Repo.transact(fn ->
      with :ok <- Hooks.emit(ctx, @order, %{"order_id" => id, "total_cents" => total}),
           do: {:ok, :ok}
    end)
  end

  for mode <- [:installation, :managed] do
    test "account rules and durable hooks run with #{mode} activation" do
      TestEnv.put_env_on_exit(:goodbase, GoodBase.ServiceAccounts,
        resolvers: [loyalty: __MODULE__]
      )

      :ok = install_choices(unquote(mode))
      start_supervised!(Live)
      %{account: account, user: user} = member_with_template_role("owner")
      scope = account_scope_fixture(user, account)
      migrate_loyalty()
      assert {:ok, _} = Host.sync()
      activate_host(unquote(mode), account.id)
      assert {:ok, []} = Administration.list(scope)
      rule(scope, @cart, "filter", "promo", %{})
      ctx = Context.account!(scope)
      cart = %{"subtotal_cents" => 1000, "total_cents" => 1000}
      assert {:ok, %{"total_cents" => 900}} = Hooks.filter(ctx, @cart, cart)
      assert {:ok, :ok} = complete(ctx, "order", 900)
      assert [job] = runs()
      assert %{"outcome" => "ok"} = DeliverJob.run(job.input, %{run_id: job.run_id, attempt: 1})

      assert Repo.query!("SELECT account_id::text, points FROM acme_loyalty.awards").rows == [
               [account.id, 9]
             ]
    end
  end

  defp activate_host(mode, account) do
    admin = Scope.for_user(AccountsFixtures.superadmin_fixture())

    attrs = %{
      contract_id: Plugins.catalog().by_id[@id].contract_id,
      settings_version: 1,
      capabilities: ~w(promo award),
      settings: %{},
      secret_refs: %{}
    }

    case mode do
      :managed -> assert {:ok, _} = Host.assign(admin, account, @id, attrs, 0)
      :installation -> assert {:ok, _} = Host.configure(admin, @id, attrs, 1)
    end
  end

  test "a rule alongside automatic awards skips an unclaimed job after reactivation" do
    caps = ~w(award mark)
    scope = rule_owner(caps)
    ctx = Context.account!(scope)

    Repo.query!(
      "CREATE TEMP TABLE order_marks(account text, id text, PRIMARY KEY(account,id)) ON COMMIT DROP"
    )

    rule(scope, @order, "action", "mark", %{"order_id" => %{"field" => "order.id"}})
    assert {:ok, :ok} = complete(ctx, "one", 900)
    assert [_, _] = jobs = runs()

    for job <- jobs do
      assert %{"outcome" => "ok"} = DeliverJob.run(job.input, %{run_id: job.run_id, attempt: 1})
    end

    assert {:ok,
            %{
              diagnostics: %{
                deliveries: %{applied: 2, includes_rules: true},
                rules: [%{status: :ready}]
              }
            }} = Administration.get(scope, @id)

    assert {:ok, %{diagnostics: %{dependencies: %{needed_by: [@id]}}}} =
             Administration.get(scope, "acme.settings")

    assert Repo.query!("SELECT points FROM acme_loyalty.awards").rows == [[9]]
    assert {:ok, :ok} = complete(ctx, "pending", 900)
    assert [_, _] = pending = runs() -- jobs
    next_command()
    assert {:ok, _} = Activation.disable(scope, @id, 1)
    assert {:ok, _} = enable(scope, @id, caps, 2)

    for job <- pending do
      assert %{"outcome" => "skipped", "reason" => "stale"} =
               DeliverJob.run(job.input, %{run_id: job.run_id, attempt: 1})
    end

    assert {:ok,
            %{
              diagnostics: %{
                deliveries: %{applied: 0, skipped: 0},
                rules: [%{status: :stale_binding}]
              }
            }} = Administration.get(scope, @id)

    assert Repo.query!("SELECT * FROM order_marks").rows == [[scope.account.id, "one"]]
  end

  test "account rules use admitted choices, fence old jobs and grant rule-only points once" do
    caps = ~w(promo credit)
    scope = rule_owner(caps)
    ctx = Context.account!(scope)
    rule(scope, @cart, "filter", "promo", %{})
    next_command()

    rule(scope, @order, "action", "credit", %{
      "order_id" => %{"field" => "order.id"},
      "cents" => %{"field" => "total"}
    })

    cart = %{"subtotal_cents" => 1000, "total_cents" => 1000}
    assert {:ok, %{"total_cents" => 900}} = Hooks.filter(ctx, @cart, cart)

    other = HooksFixtures.account(AccountsFixtures.account_fixture().id)
    assert {:ok, ^cart} = Hooks.filter(other, @cart, cart)
    assert {:ok, :ok} = complete(other, "one", 1000)
    assert {:ok, :ok} = complete(ctx, "one", 899)
    assert [] = runs()
    assert {:ok, :ok} = complete(ctx, "one", 900)
    assert [run] = runs()
    attempt = fn n -> DeliverJob.run(run.input, %{run_id: run.run_id, attempt: n}) end
    assert %{"outcome" => "ok"} = attempt.(1)
    assert %{"outcome" => "duplicate"} = attempt.(2)

    assert Repo.query!("SELECT account_id::text, points FROM acme_loyalty.awards").rows == [
             [scope.account.id, 9]
           ]

    next_command()
    assert {:ok, _} = Activation.disable(scope, @id, 1)
    assert {:ok, _} = enable(scope, @id, caps, 2)
    assert %{"outcome" => "skipped", "reason" => "stale"} = attempt.(3)
    assert {:ok, ^cart} = Hooks.filter(ctx, @cart, cart)
  end

  setup_all do
    root = Path.join(System.tmp_dir!(), "gb_packages_" <> Ecto.UUID.generate())
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    Code.require_file(Path.join(@fixtures, "shop/lib/adapter.ex"))

    for app <- [:acme_loyalty, :acme_settings] do
      name = Atom.to_string(app)

      src =
        case System.get_env("GOODBASE_TEST_PACKAGES") do
          nil -> Path.join(@fixtures, name)
          path -> Path.join([path, name, "package"])
        end

      dir = Path.join(root, name)
      File.cp_r!(src, dir)
      ebin = Path.join(dir, "ebin")
      File.mkdir_p!(ebin)
      true = Code.prepend_path(ebin)

      {:ok, modules, _} =
        Kernel.ParallelCompiler.compile_to_path(Path.wildcard(Path.join(dir, "lib/*.ex")), ebin,
          return_diagnostics: true
        )

      :ok = :application.load({:application, app, [vsn: ~c"1.1.0", modules: modules]})

      on_exit(fn ->
        Application.unload(app)
        Code.delete_path(ebin)

        for m <- modules do
          :code.purge(m)
          :code.delete(m)
        end

        File.rm_rf!(dir)
      end)
    end

    :ok
  end

  setup do
    old = :persistent_term.get(Hooks)

    on_exit(fn ->
      :persistent_term.put(Hooks, old)
      Reconciler.repair()
    end)

    TestEnv.put_env_on_exit(:goodbase, Plugins, admitted: [@record, @settings])

    TestEnv.put_env_on_exit(:goodbase, Hooks,
      sources: [CommerceSource, Settings],
      activation: {FakeActivation, self()},
      delivery: {RecordingDelivery, self()}
    )

    :ok = Hooks.validate!()
    %{catalog: Plugins.catalog(), rt: :persistent_term.get(Hooks)}
  end

  test "static admission enforces the boot ports without publishing" do
    old = Plugins.catalog()
    opts = Application.fetch_env!(:goodbase, Hooks)

    for key <- [:activation, :delivery] do
      TestEnv.put_env_on_exit(:goodbase, Hooks, Keyword.delete(opts, key))
      assert_raise ArgumentError, ~r/requires #{key}/, fn -> Deployment.catalog!() end
    end

    TestEnv.put_env_on_exit(
      :goodbase,
      Hooks,
      Keyword.put(opts, :admission, {HooksFixtures.FakeAdmission, []})
    )

    assert_raise ArgumentError, ~r/conflicting plugin admission/, fn -> Deployment.catalog!() end
    assert Plugins.catalog() == old
  end

  test "host name and module conflicts are independent of version", %{tmp_dir: dir, catalog: c} do
    for {other, kind} <- [{"91_first.exs", "name"}, {"91_second.exs", "module"}] do
      dir = Path.join(dir, kind)
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "90_first.exs"), "defmodule Example.First do\nend")

      File.write!(
        Path.join(dir, other),
        if(kind == "name",
          do: "defmodule Example.Second do\nend",
          else: "defmodule Example.First do\nend"
        )
      )

      assert_raise ArgumentError, ~r/duplicate migration #{kind}/, fn ->
        History.check!(c, [dir], %{shop: dir}, @id)
      end
    end
  end

  test "empty releases tolerate repeated host names but still reject orphan wrappers", %{
    tmp_dir: dir,
    catalog: c
  } do
    for n <- [91, 92],
        do: File.write!(Path.join(dir, "#{n}_host.exs"), "defmodule Host#{n} do\nend")

    assert %{chains: chains} = History.check!(%Catalog{}, [dir], %{}, :release)
    assert chains == %{}
    File.rm!(Path.join(dir, "92_host.exs"))
    History.generate!(History.check!(c, [dir], %{shop: dir}, @id), @id)

    assert_raise ArgumentError, ~r/orphan wrapper/, fn ->
      History.check!(%Catalog{}, [dir], %{}, :release)
    end
  end

  test "qualified IDs and package module names survive wrapper generation", %{
    tmp_dir: dir,
    catalog: c
  } do
    plugin = c.by_id[@id]
    a = %{plugin | id: "a_b.c", migration: Elixir.Schema.Migration}
    b = %{plugin | id: "a.b_c", schema: %{plugin.schema | prefix: "other_schema"}}
    catalog = %{c | by_id: %{a.id => a, b.id => b}, order: [a.id, b.id]}
    check = fn id -> History.check!(catalog, [dir], %{shop: dir}, id) end
    [first, _] = History.generate!(check.(a.id), a.id)
    assert [_, _] = History.generate!(check.(b.id), b.id)
    assert length(check.(nil).files) == 4
    {[{mod, beam}], _} = Code.with_diagnostics(fn -> Code.compile_file(first) end)

    on_exit(fn ->
      :code.purge(mod)
      :code.delete(mod)
    end)

    {:ok, {^mod, [imports: imports]}} = :beam_lib.chunks(beam, [:imports])
    for direction <- [:up, :down], do: assert({Elixir.Schema.Migration, direction, 1} in imports)
  end

  test "pinned history checks all bytes and global timestamps", %{tmp_dir: dir, catalog: c} do
    check = fn id -> History.check!(c, [dir], %{shop: dir}, id) end
    File.write!(Path.join(dir, "20991231235959_host.exs"), "defmodule Host do\nend\n")
    assert_raise ArgumentError, fn -> check.(nil) end
    [first, second] = History.generate!(check.(@id), @id)
    assert String.contains?(first, "21000101000000_")
    assert [] == History.generate!(check.(nil), @id)
    File.rm!(second)
    assert [^second] = History.generate!(check.(@id), @id)
    assert_raise ArgumentError, fn -> History.check!(%Catalog{}, [dir], %{}) end
    assert_raise ArgumentError, fn -> History.check!(c, [dir], %{}) end
    File.write!(Path.join(dir, "20991231235959_other.exs"), "")
    assert_raise ArgumentError, ~r/duplicate migration/, fn -> check.(nil) end
    File.rm!(Path.join(dir, "20991231235959_other.exs"))
    down = Application.app_dir(:acme_loyalty, "priv/plugin/sql/versions/v02/v02_down.sql")
    bytes = File.read!(down)

    try do
      File.write!(down, bytes <> " ")
      assert_raise ArgumentError, fn -> check.(nil) end
      File.rm!(down)
      assert_raise File.Error, fn -> check.(nil) end
    after
      File.write!(down, bytes)
    end

    File.write!(first, "# changed", [:append])
    assert_raise ArgumentError, fn -> check.(nil) end
  end

  test "retention reserves schema and identity without registering handlers", %{catalog: catalog} do
    record =
      Map.take(@record, [:id, :app, :owner, :migration])
      |> Map.merge(%{prefix: "acme_loyalty", target: 2})

    TestEnv.put_env_on_exit(:goodbase, Plugins, retained_migrations: [record])
    frozen = Deployment.catalog!()
    assert [r] = frozen.retained
    assert frozen.by_id == %{}
    assert frozen.handlers == %{}
    assert :error = Catalog.fetch_handler(frozen, @id, "award")

    for duplicate <- [record, %{record | id: "other.loyalty"}] do
      TestEnv.put_env_on_exit(:goodbase, Plugins,
        admitted: [@record],
        retained_migrations: [duplicate]
      )

      assert_raise ArgumentError, ~r/duplicate (id|schema.prefix)/, fn ->
        Deployment.catalog!()
      end
    end

    assert r.schema == catalog.by_id[@id].schema
    assert :error == Catalog.fetch(frozen, @id)

    for invalid <- [%{record | target: 100}, %{record | prefix: "public"}, %{record | target: 1}] do
      assert_raise ArgumentError, fn -> Catalog.resolve!([], %{}, [invalid]) end
    end
  end

  defp migrate_loyalty do
    for tag <- ~w(v01 v02) do
      :acme_loyalty
      |> Application.app_dir("priv/plugin/sql/versions/#{tag}/#{tag}_up.sql")
      |> File.read!()
      |> String.replace("$SCHEMA$", "acme_loyalty")
      |> String.split("--SPLIT--")
      |> Enum.each(&Repo.query!(&1))
    end

    Repo.query!("COMMENT ON TABLE acme_loyalty.schema_version IS 'AcmeLoyalty version=2'")
  end

  defp installed do
    TestEnv.put_env_on_exit(:goodbase, Hooks,
      sources: [CommerceSource, Settings],
      activation: {Activation, nil},
      delivery: {DeliveryAdapter, with_effect: &Activation.with_local_effect/3}
    )

    :ok = Hooks.validate!()
    start_supervised!(Live)
    %{account: account, user: user} = member_with_template_role("owner")
    account_scope_fixture(user, account)
  end

  defp enable(scope, id, capabilities, revision) do
    attrs = %{
      contract_id: Plugins.catalog().by_id[id].contract_id,
      settings_version: 1,
      settings: %{},
      secret_refs: %{},
      capabilities: capabilities
    }

    Activation.enable(scope, id, attrs, revision)
  end

  defp runs, do: Repo.all(from r in Run, where: r.flow_slug == "hooks_deliver")

  defp next_command do
    # The test sandbox wraps separate commands in one PostgreSQL transaction.
    Repo.query!("SELECT set_config('goodbase.plugin_read','off',true)")
  end

  test "account activation gates packaged filters and committed PgFlow attempts" do
    scope = installed()
    ctx = Context.account!(scope)
    other = HooksFixtures.account(AccountsFixtures.account_fixture().id)
    caps = ~w(discount award)
    assert {:error, :unavailable} = enable(scope, @id, caps, 0)
    migrate_loyalty()
    assert {:error, :unavailable} = enable(scope, @id, caps, 0)
    assert {:ok, _} = enable(scope, "acme.settings", ["defaults"], 0)
    assert {:ok, _} = enable(scope, @id, caps, 0)
    assert {:error, :conflict} = Activation.disable(scope, "acme.settings", 1)

    assert {:ok, %{"time_zone" => "Europe/Paris"}} =
             Hooks.filter(ctx, "accounts.settings.defaults", %{"time_zone" => "UTC"})

    cart = %{"subtotal_cents" => 1000, "total_cents" => 1000}
    assert {:ok, ^cart} = Hooks.filter(other, "commerce.cart.total", cart)
    assert {:ok, %{"total_cents" => 900}} = Hooks.filter(ctx, "commerce.cart.total", cart)

    emit = fn ->
      Hooks.emit(ctx, "commerce.order.completed", %{"order_id" => "one", "total_cents" => 900})
    end

    assert {:error, :undo} =
             Repo.transact(fn ->
               :ok = emit.()
               {:error, :undo}
             end)

    assert [] = runs()
    assert {:ok, :ok} = Repo.transact(fn -> {:ok, emit.()} end)
    assert [run] = runs()
    attempt = fn n -> DeliverJob.run(run.input, %{run_id: run.run_id, attempt: n}) end
    assert %{"outcome" => "ok"} = attempt.(1)
    assert %{"outcome" => "ok"} = attempt.(2)

    assert Repo.query!("SELECT account_id::text, points FROM acme_loyalty.awards").rows == [
             [ctx.account_id, 9]
           ]

    next_command()
    assert {:ok, _} = Activation.disable(scope, @id, 1)
    assert {:ok, _} = enable(scope, @id, caps, 2)
    assert %{"outcome" => "skipped", "reason" => "stale"} = attempt.(3)
  end

  test "a reconciled packaged observer receives committed core invitations" do
    scope = installed()
    account = scope.account.id
    Process.register(self(), Shop.Adapter)
    assert {:ok, _} = enable(scope, "acme.settings", ["invited", "receipt"], 0)
    assert %{children: 1} = Reconciler.repair()
    email = AccountsFixtures.unique_user_email()
    assert {:ok, member} = GoodBase.Accounts.invite_user_to_account(scope, email, [])
    assert_receive {:invited, ^account, data}, 3000
    assert data == %{"user_id" => member.user_id, "account_user_id" => member.id}
    assert [run] = runs()
    assert %{"outcome" => "ok"} = DeliverJob.run(run.input, %{run_id: run.run_id, attempt: 1})
    assert_received {:receipt, ^account, ^data}
    next_command()
    assert {:ok, _} = Activation.disable(scope, "acme.settings", 1)
    assert %{children: 0} = Reconciler.repair()
    refute_received {:invited, _, _}
  end

  test "loyalty retries, rollback and generation changes", %{rt: rt, catalog: c} do
    migrate_loyalty()
    assert Schema.ready?(Repo, c.by_id[@id])
    a = HooksFixtures.account()
    b = HooksFixtures.account()
    original = FakeActivation.enable(a.account_id, @id, ~w(discount award))
    Contract.loyalty(%{rt: rt, a: a, b: b}, RecordingDelivery)

    emit = fn order ->
      Dispatcher.emit(rt, a, "commerce.order.completed", %{
        "order_id" => order,
        "total_cents" => 900
      })
    end

    assert {:error, :undo} =
             Repo.transact(fn ->
               :ok = emit.("undo")
               {:error, :undo}
             end)

    assert [] == RecordingDelivery.drain(rt)
    Repo.transact(fn -> {:ok, emit.("stale")} end)
    FakeActivation.disable(a.account_id, @id)
    data = %{"subtotal_cents" => 1000, "total_cents" => 1000}
    assert {:ok, ^data} = Hooks.filter(a, "commerce.cart.total", data)
    refute FakeActivation.enable(a.account_id, @id, ~w(discount award)) == original
    assert [:ok, {:error, :stale_binding}] = RecordingDelivery.drain(rt)
    Repo.transact(fn -> {:ok, emit.("new")} end)
    assert [:ok, :ok] = RecordingDelivery.drain(rt)

    assert Repo.query!(
             "SELECT account_id::text,order_id,points FROM acme_loyalty.awards ORDER BY order_id"
           ).rows == [[a.account_id, "new", 9], [a.account_id, "one", 9]]

    Repo.query!("COMMENT ON TABLE acme_loyalty.schema_version IS 'AcmeLoyalty version=3'")
    refute Schema.ready?(Repo, c.by_id[@id])
  end

  test "stateless defaults and live observation after commit", %{rt: rt, catalog: c} do
    assert Schema.ready?(nil, c.by_id["acme.settings"])
    assert c.by_id["acme.settings"].extensions["settings"] == %{"version" => 1, "fields" => %{}}
    a = HooksFixtures.account()
    FakeActivation.enable(a.account_id, "acme.settings", ~w(defaults updated))

    assert {:ok, %{"time_zone" => "Europe/Paris"} = data} =
             Hooks.filter(a, "accounts.settings.defaults", %{"time_zone" => "UTC"})

    Repo.transact(fn -> {:ok, Hooks.emit(a, "accounts.settings.updated", data)} end)
    refute_received {:settings, _}
    assert [:ok] = RecordingDelivery.drain(rt)
    assert_received {:settings, ^data}
  end
end

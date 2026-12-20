defmodule GoodBase.Plugins.SurfacesTest do
  use ExUnit.Case, async: false
  import GoodBase.AuthorizationFixtures
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Authorization, Hooks, Plugins, Repo, TestEnv}
  alias GoodBase.Authorization.Features.Plugin
  alias GoodBase.Plugins.{Administration, Surfaces}
  @id "acme.loyalty"
  @entry SurfaceFixture.Loyalty
  @record %{
    activation: :account,
    id: @id,
    app: :surface_fixture,
    entry: @entry,
    adapter: __MODULE__,
    grants: []
  }
  @input %{"points" => 3}
  @compile {:no_warn_undefined, SurfaceFixture.Loyalty}

  defmodule Provider do
    @compile {:no_warn_undefined, SurfaceFixture.Loyalty}
    @moduledoc false
    def manifest, do: Map.put(SurfaceFixture.Loyalty.manifest(), "id", "optional.shop")
    def services, do: []
    def handle(_, _, _, _), do: :ok
    def call(_, _, _, _), do: :ok
  end

  def authorize(_, "plugin:acme.loyalty:adjust", %{
        plugin_id: @id,
        operation: "adjust",
        channel: :page
      }),
      do: :deny

  def authorize(_, _, _), do: :continue

  def services, do: []
  def call(_, _, _, _), do: :ok
  def extensions, do: Process.get(:extensions, @entry.extensions())
  def surface_operations, do: ~w(balance adjust)
  def worker_keys, do: ["sync"]

  def tick("sync", ctx, services) do
    send(Application.fetch_env!(:goodbase, :surface_tick), {:tick, ctx, services})
    :ok
  end

  def surface(op, scope, ref, input) do
    send(self(), {:called, op, ref.account_id})

    if op == "adjust" do
      assert Repo.in_transaction?()
      assert [["on"]] == Repo.query!("SELECT current_setting('goodbase.plugin_read',true)").rows
      Repo.update!(Ecto.Changeset.change(scope.user, metadata: input))
    end

    if Process.get(:invalid),
      do: {:ok, %{"secret" => "private"}},
      else: @entry.handle(op, %{"account_id" => ref.account_id}, input, nil)
  end

  setup_all do
    path =
      System.get_env("GOODBASE_SURFACE_PACKAGE", Path.expand("../../fixtures/surfaces", __DIR__))

    [@entry] = for {module, _} <- Code.compile_file("lib/loyalty.ex", path), do: module

    :ok =
      :application.load(
        {:application, :surface_fixture, [vsn: ~c"1.1.0", modules: [@entry, Provider]]}
      )

    on_exit(fn ->
      Application.unload(:surface_fixture)
      :code.purge(@entry)
      :code.delete(@entry)
    end)
  end

  setup do
    Sandbox.mode(Repo, :auto)
    old = Hooks.runtime()

    on_exit(fn ->
      Plugins.Reconciler.repair()
      :persistent_term.put(Hooks, old)
      Sandbox.mode(Repo, :manual)
    end)

    TestEnv.put_env_on_exit(:goodbase, Plugins, admitted: [@record])

    assert Plugin in Authorization.Catalog.features()
    Hooks.validate!()
    entry = Plugins.catalog().activation[@id]

    attrs = %{
      contract_id: entry.contract_id,
      settings_version: 1,
      settings: %{},
      secret_refs: %{},
      capabilities: ~w(balance adjust)
    }

    %{attrs: attrs}
  end

  defp owner do
    %{user: user, account: account} = member_with_template_role("owner")

    on_exit(fn ->
      Repo.delete!(account)
      Repo.delete!(user)
    end)

    account_scope_fixture(user, account)
  end

  test "disabled inventory, isolation, scoped discovery and revocation", %{attrs: attrs} do
    a = owner()
    b = owner()

    assert {:ok,
            [
              %{
                revision: 0,
                status: :disabled,
                installed: %{version: "1.1.0", workers: [%{desired: false}]}
              }
            ]} = Administration.list(b)

    assert {:error, :unauthorized} = Administration.inventory(a)

    assert {:ok, [%{id: @id, ready: true}]} =
             Administration.inventory(%{a | user: %{a.user | superadmin: true}})

    assert {:error, :unauthorized} = Administration.list(%{a | impersonator: %{}})
    assert {:ok, %{generation: g}} = Administration.enable(a, @id, attrs, 0)
    assert {:ok, []} = Surfaces.visible(b, :dashboard)
    assert {:error, :not_found} = Surfaces.read(b, @id, "balance", %{}, :api)
    assert {:error, :not_found} = Surfaces.write(b, @id, "adjust", g, @input, :page)

    assert {:ok, [%{pages: [%{actions: ["adjust"]}], generation: ^g}]} =
             Surfaces.visible(a, :dashboard)

    assert {:ok, %{generation: ^g, data: %{"points" => 10}}} =
             Surfaces.read(a, @id, "balance", %{}, :mcp)

    assert_received {:called, "balance", _}

    assert {:ok, _} =
             Authorization.set_account_permissions(a.account, :custom, [
               "plugin:acme.loyalty:view"
             ])

    assert {:ok, [%{pages: [%{actions: []}]}]} = Surfaces.visible(a, :dashboard)
    assert {:error, :unauthorized} = Surfaces.write(a, @id, "adjust", g, @input, :api)
    assert {:error, :unauthorized} = Administration.disable(a, @id, 1)
    Repo.delete!(a.account_user)
    assert {:error, :unauthorized} = Surfaces.read(a, @id, "balance", %{}, :page)
    assert {:error, :unauthorized} = Surfaces.visible(a, :dashboard)
    refute_received {:called, _, _}
  end

  test "writes hold the binding lock, roll back invalid output and reject stale forms", %{
    attrs: attrs
  } do
    a = owner()
    assert {:ok, %{generation: g}} = Administration.enable(a, @id, attrs, 0)
    assert {:error, :stale} = Administration.enable(a, @id, attrs, 0)
    assert {:error, :not_found} = Surfaces.write(a, @id, "adjust", g, @input, :mcp)

    assert {:error, :invalid_input} =
             Surfaces.write(
               a,
               @id,
               "adjust",
               g,
               Map.put(@input, "account_id", a.account.id),
               :api
             )

    assert {:error, :not_found} = Surfaces.read(a, @id, "adjust", @input, :page)
    assert {:ok, _} = Administration.disable(a, @id, 1)
    assert {:ok, %{generation: fresh}} = Administration.enable(a, @id, attrs, 2)
    assert {:error, :stale} = Surfaces.write(a, @id, "adjust", g, @input, :api)
    refute_received {:called, _, _}
    Process.put(:invalid, true)
    assert {:error, :callback_failed} = Surfaces.write(a, @id, "adjust", fresh, @input, :page)
    refute Repo.reload!(a.user).metadata == @input
    Process.delete(:invalid)
    assert {:ok, %{data: @input}} = Surfaces.write(a, @id, "adjust", fresh, @input, :page)
    assert Repo.reload!(a.user).metadata == @input
    assert {:ok, _} = Administration.configure(a, @id, %{attrs | capabilities: ["balance"]}, 3)
    assert {:error, :not_found} = Surfaces.write(a, @id, "adjust", fresh, @input, :api)
  end

  test "admission binds schema versions, optional providers and worker keys", %{attrs: attrs} do
    ext = @entry.extensions()

    assert %{"sync" => %{callback: __MODULE__, interval: 60_000, timeout: 5000}} =
             Plugins.catalog().activation[@id].workers

    assert Enum.all?(Plugin.permissions(), &(&1.default_roles == []))

    for worker <- [%{"id" => "unknown", "interval" => 1, "timeout" => 1}, hd(ext.workers)] do
      Process.put(:extensions, %{ext | workers: [worker | ext.workers]})
      assert_raise ArgumentError, fn -> Hooks.validate!() end
    end

    [read, write] = ext.surfaces

    for bad <- [
          put_in(read, ["page", "actions"], ["balance"]),
          %{read | "input" => %{"scope" => "string"}},
          %{read | "channels" => ["unsafe"]}
        ] do
      Process.put(:extensions, %{ext | surfaces: [bad, write]})
      assert_raise ArgumentError, fn -> Hooks.validate!() end
    end

    Process.put(:extensions, %{
      ext
      | surfaces: [%{read | "version" => 2}, Map.put(write, "provider", "optional.shop")]
    })

    Hooks.validate!()
    entry = Plugins.catalog().activation[@id]
    refute entry.contract_id == attrs.contract_id
    refute "adjust" in entry.capabilities
    assert entry.surface.missing == %{"adjust" => "optional.shop"}
  end

  test "unready installation suppresses dispatch and permits disable", %{attrs: attrs} do
    a = owner()
    assert {:ok, _} = Administration.enable(a, @id, attrs, 0)
    runtime = Hooks.runtime()
    :persistent_term.put(Hooks, put_in(runtime.plugins.by_id[@id].version, "2.0.0"))
    assert {:ok, []} = Surfaces.visible(a, :dashboard)
    assert {:error, :unavailable} = Surfaces.read(a, @id, "balance", %{}, :api)
    assert {:ok, %{status: {:blocked, :catalog}}} = Administration.get(a, @id)
    assert {:ok, _} = Administration.disable(a, @id, 1)
    refute_received {:called, _, _}
  end

  test "2B starts one approved worker and fences its saved service after disable", %{attrs: attrs} do
    TestEnv.put_env_on_exit(:goodbase, :surface_tick, self())
    a = owner()

    assert {:ok, %{generation: g}} =
             Administration.enable(a, @id, %{attrs | capabilities: ["sync"]}, 0)

    assert %{children: 1} = Plugins.Reconciler.repair()
    assert_receive {:tick, %{generation: ^g}, services}, 3000

    assert {:ok, %{workers: [%{desired: true, observed: :leased}], reconciliation: :ready}} =
             Administration.diagnostics(a, @id, 1, g)

    assert {:ok, %{installed: %{workers: [%{desired: false, observed: :not_requested}]}}} =
             Administration.get(owner(), @id)

    refute_received {:tick, _, _}
    assert %{children: 1} = Plugins.Reconciler.repair()
    assert {:ok, :active} = services.write.(fn -> {:ok, :active} end)
    assert {:ok, _} = Administration.disable(a, @id, 1)
    assert {:error, :stale_binding} = services.write.(fn -> flunk("retired worker ran") end)
    assert %{children: 0} = Plugins.Reconciler.repair()
  end

  test "a stalled reconciler cannot hang inspection or turn unavailable status into zero", %{
    attrs: attrs
  } do
    TestEnv.put_env_on_exit(:goodbase, :surface_tick, self())
    a = owner()
    :sys.suspend(Plugins.Reconciler)

    try do
      assert {:ok, row} = Administration.enable(a, @id, %{attrs | capabilities: ["sync"]}, 0)

      assert {:ok,
              %{
                reconciliation: :unavailable,
                deliveries: :unavailable,
                workers: [%{desired: true, observed: :unavailable}]
              }} =
               Administration.diagnostics(a, @id, 1, row.generation)

      assert {:ok, _} = Administration.disable(a, @id, 1)
    after
      :sys.resume(Plugins.Reconciler)
    end

    refute_received {:tick, _, _}
  end

  test "concurrent first enable and configuration saves each admit one revision", %{attrs: attrs} do
    a = owner()

    for {op, revision, caps} <- [{:enable, 0, attrs.capabilities}, {:configure, 1, ["balance"]}] do
      tasks =
        for _ <- 1..2,
            do:
              Task.async(fn ->
                apply(Administration, op, [a, @id, %{attrs | capabilities: caps}, revision])
              end)

      assert [{:error, :stale}, {:ok, _}] = Enum.sort(Task.await_many(tasks))
    end

    assert {:ok, %{revision: 2}} = Administration.get(a, @id)
  end

  test "a missing optional provider retires only dependent capabilities", %{attrs: attrs} do
    a = owner()
    ext = @entry.extensions()
    [read, write] = ext.surfaces

    Process.put(:extensions, %{
      ext
      | surfaces: [read, Map.put(write, "provider", "optional.shop")]
    })

    provider = %{@record | id: "optional.shop", entry: Provider, adapter: Provider}
    TestEnv.put_env_on_exit(:goodbase, Plugins, admitted: [@record, provider])
    Hooks.validate!()
    attrs = %{attrs | contract_id: Plugins.catalog().by_id[@id].contract_id}
    assert {:ok, %{generation: g}} = Administration.enable(a, @id, attrs, 0)
    TestEnv.put_env_on_exit(:goodbase, Plugins, admitted: [@record])
    Hooks.validate!()
    assert {:ok, [%{actions: [], reads: ["balance"]}]} = Surfaces.visible(a, :dashboard)
    assert {:ok, %{generation: ^g}} = Surfaces.read(a, @id, "balance", %{}, :api)
    assert {:error, :not_found} = Surfaces.write(a, @id, "adjust", g, @input, :api)

    assert {:error, :stale_binding} =
             Plugins.Activation.check(
               %Hooks.Binding{account_id: a.account.id, plugin_id: @id, generation: g},
               "adjust"
             )

    assert {:error, %{code: :unknown}} = Administration.configure(a, @id, attrs, 1)
  end

  test "removing a package keeps its orphan manageable", %{attrs: attrs} do
    a = owner()
    assert {:ok, _} = Administration.enable(a, @id, attrs, 0)
    TestEnv.put_env_on_exit(:goodbase, Plugins, admitted: [])
    Hooks.validate!()
    assert {:ok, %{installed: nil, status: {:blocked, :catalog}}} = Administration.get(a, @id)
    assert {:error, :not_found} = Surfaces.read(a, @id, "balance", %{}, :api)
    assert {:ok, %{enabled: false}} = Administration.disable(a, @id, 1)
    refute_received {:called, _, _}
  end

  test "discovery and dispatch agree on resource policy", %{attrs: attrs} do
    a = owner()
    assert {:ok, %{generation: g}} = Administration.enable(a, @id, attrs, 0)
    TestEnv.put_env_on_exit(:goodbase, :extra_authorization_policies, surfaces: __MODULE__)
    assert {:ok, [%{actions: []}]} = Surfaces.visible(a, :dashboard)
    assert {:ok, [%{actions: ["adjust"]}]} = Surfaces.visible(a, :api)
    assert {:error, :unauthorized} = Surfaces.write(a, @id, "adjust", g, @input, :page)
    refute_received {:called, _, _}
  end

  test "release projection matches the published permission and tool index" do
    expected = Plugins.surfaces()
    assert expected[@id].operations["balance"]["tool"] == "loyalty_balance"
    assert :ok = Authorization.Catalog.validate!()
    runtime = Hooks.runtime()

    try do
      :persistent_term.erase(Hooks)
      assert Plugins.surfaces() == expected

      assert Enum.map(Plugin.permissions(), & &1.name) ==
               ~w(plugin:acme.loyalty:adjust plugin:acme.loyalty:view)

      assert :absent == :persistent_term.get(Hooks, :absent)
    after
      :persistent_term.put(Hooks, runtime)
    end
  end
end

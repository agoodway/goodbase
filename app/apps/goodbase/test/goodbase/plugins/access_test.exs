defmodule GoodBase.Plugins.AccessTest do
  use ExUnit.Case, async: false
  import GoodBase.AuthorizationFixtures
  alias Ecto.Adapters.SQL.Sandbox

  alias GoodBase.{
    AccountsFixtures,
    Authorization,
    DomainExtensions,
    Hooks,
    MCP,
    Plugins,
    Repo,
    TestEnv
  }

  alias GoodBase.Accounts.Scope
  alias GoodBase.HooksFixtures.CommerceSource
  alias GoodBase.MCP.{CompositeServer, Policy, Result}
  alias GoodBase.Plugins.{Access, Administration, Registration}
  alias PgFlow.Worker.Bootstrap

  defmodule QueuedWrite do
    use PgFlow.Job
    alias GoodBase.Accounts.{Account, User}
    @job queue: :plugin_access_test
    perform do
      fn input, _ctx ->
        user = Repo.get!(User, input["user"])
        account = Repo.get!(Account, input["account"])
        scope = account_scope_fixture(user, account)
        Plugins.Surfaces.write(scope, "test.native", "write", input["generation"], %{}, :api)
      end
    end
  end

  defmodule Feature do
    def name, do: "Native"
    def key, do: "native"

    def permissions,
      do: [
        %GoodBase.Authorization.Permission{
          name: "native:read",
          description: "Native read",
          default_roles: []
        }
      ]
  end

  defmodule Tools do
    use GoodBase.MCP.Tools
    access "native_read", scope: :read, permission: "native:read"
    access "native_write", scope: :write, permission: "native:read"
    access "native://item", kind: :resource, scope: :read, permission: "native:read"
    access "prompt:native_prompt", kind: :prompt, scope: :read, permission: "native:read"

    tool "native_read", "Native read" do
      run(fn _, state ->
        send(self(), :native_read)
        {:ok, Result.ok(%{}), state}
      end)
    end

    tool "native_write", "Native write" do
      run(fn args, state ->
        send(self(), {:native_write, Repo.managed_transaction?()})

        account = Repo.reload!(MCP.Context.current().scope.account)
        Repo.update!(Ecto.Changeset.change(account, name: account.name <> "!"))

        cond do
          args["retry"] ->
            {:ok, CompositeServer.retry_write(Result.error("conflict")), state}

          args["fail"] ->
            {:ok, Result.error("failed"), state}

          true ->
            {:ok, Result.ok(%{"written" => true}), state}
        end
      end)
    end

    resource "native://item", "Native Item" do
      read(fn _uri, state -> {:ok, "native item", state} end)
    end

    prompt "native_prompt", "Native Prompt" do
      render(fn _args, state -> {:ok, "native prompt", state} end)
    end
  end

  defmodule Duplicate do
    use GoodBase.MCP.Tools
    access "whoami", scope: :read, permission: "native:read"

    tool "whoami", "Duplicate" do
      run(fn _, state -> {:ok, Result.ok(%{}), state} end)
    end
  end

  @id "test.native"
  @permission "plugins:view"

  def manifest do
    %{
      "format" => 1,
      "id" => @id,
      "version" => "1.0.0",
      "host_api" => "~> 1.0",
      "requires" => [],
      "handlers" => [],
      "services" => [],
      "schema" => nil
    }
  end

  def handle(_, _, _, _), do: :ok

  def hooks, do: Enum.take(CommerceSource.hooks(), 1)
  def contract_version, do: Process.get(:version, 1)
  def services, do: []

  def call(%{scope: scope}, request, next) do
    GoodBase.PluginAccessFixtures.cycle!(scope, @id, attrs())
    next.(request)
  end

  def call(_, _, _, _), do: :ok
  def surface_operations, do: ~w(read write)

  def extensions do
    ops =
      for kind <- surface_operations() do
        %{
          "id" => kind,
          "permission" => kind,
          "description" => kind,
          "kind" => kind,
          "version" => 1,
          "channels" => ["api"],
          "input" => %{},
          "output" => %{}
        }
      end

    %{surfaces: ops, sources: [__MODULE__]}
  end

  def surface(kind, scope, ref, _) do
    assert ref.account_id == scope.account.id
    if kind == "write", do: assert(Repo.in_transaction?())
    data = %{"subtotal_cents" => 1, "total_cents" => 1}
    assert {:ok, ^data} = Hooks.filter(Hooks.Context.account!(scope), "commerce.cart.total", data)
    send(self(), {:called, kind})
    {:ok, %{}}
  end

  def registrations do
    Process.get(:extra, []) ++
      [
        %{
          kind: :navigation,
          key: "view",
          capability: "view",
          owns: true,
          options: %{permission: @permission, path: "/dashboard/test"}
        }
      ]
  end

  def validate!(_), do: :ok

  defp install(mode) do
    record = %{
      id: @id,
      app: :access_fixture,
      entry: __MODULE__,
      adapter: __MODULE__,
      grants: [],
      allowed_kinds: [:navigation, :permission_feature, :mcp_component],
      activation: mode
    }

    Application.put_env(:goodbase, Plugins,
      admitted: [record],
      registration_validators: [
        navigation: __MODULE__,
        permission_feature: DomainExtensions,
        mcp_component: DomainExtensions
      ]
    )

    Hooks.validate!()
    if mode == :installation, do: Plugins.Host.sync()
    [row] = Registration.list(Plugins.catalog(), :navigation)
    row
  end

  setup do
    Sandbox.mode(Repo, :auto)
    old = Hooks.runtime()

    :ok =
      :application.load(
        {:application, :access_fixture,
         [vsn: ~c"1.0.0", modules: [__MODULE__, Feature, Tools, Duplicate]]}
      )

    TestEnv.put_env_on_exit(:goodbase, Plugins, [])

    on_exit(fn ->
      :persistent_term.put(Hooks, old)

      Repo.query!("DELETE FROM plugin_installations WHERE plugin_id IN ($1, $2, $3)", [
        @id,
        "test.dependent",
        "test.provider"
      ])

      Application.unload(:access_fixture)
      Sandbox.mode(Repo, :manual)
    end)

    %{user: user, account: account} = member_with_template_role("owner")

    on_exit(fn ->
      Repo.delete!(account)
      Repo.delete!(user)
    end)

    %{scope: account_scope_fixture(user, account)}
  end

  defp attrs do
    %{
      contract_id: Plugins.catalog().activation[@id].contract_id,
      settings_version: 1,
      settings: %{},
      secret_refs: %{},
      capabilities: ~w(view read write)
    }
  end

  test "account access pins the admitted operation and generation across reactivation", %{
    scope: scope
  } do
    row = install(:account)
    assert {:error, :unavailable} = Access.authorize(scope, row, @permission)
    assert {:ok, _} = Administration.enable(scope, @id, attrs(), 0)
    assert {:ok, ref} = Access.authorize(scope, row, @permission)
    assert Access.current?(ref)
    assert {:error, :unavailable} = Access.authorize(scope, %{row | key: "fake"}, @permission)

    assert {:error, :unavailable} =
             Access.authorize(
               %{scope | account: %{scope.account | id: Ecto.UUID.generate()}},
               row,
               @permission
             )

    GoodBase.PluginAccessFixtures.cycle!(scope, @id, attrs())
    refute Access.current?(ref)
    assert {:ok, _} = Access.authorize(scope, row, @permission)
  end

  test "native access follows assignment, revocation and replacement generations", %{scope: scope} do
    row = install(:managed)
    admin = AccountsFixtures.superadmin_fixture()
    on_exit(fn -> Repo.delete!(admin) end)
    actor = Scope.for_user(admin)
    account = scope.account.id
    assert {:ok, _} = Plugins.Host.sync()
    assert {:error, :not_found} = Administration.enable(scope, @id, attrs(), 0)
    assert {:error, :unavailable} = Access.authorize(scope, row, @permission)
    assert {:ok, _} = Plugins.Host.assign(actor, account, @id, attrs(), 0)
    assert {:ok, ref} = Access.authorize(scope, row, @permission)
    assert {:ok, _} = Plugins.Host.revoke(actor, account, @id, 1)
    refute Access.current?(ref)
    assert {:ok, _} = Plugins.Host.assign(actor, account, @id, attrs(), 2)
    refute Access.current?(ref)
    assert {:ok, _} = Access.authorize(scope, row, @permission)
  end

  test "installation rechecks the account, permission and contract using the host projection", %{
    scope: scope
  } do
    row = install(:installation)
    assert {:ok, ref} = Access.authorize(scope, row, @permission)
    assert Access.current?(ref)
    assert {:ok, _} = Authorization.set_account_permissions(scope.account, :custom, [])
    refute Access.current?(ref)
    assert {:error, :unavailable} = Access.authorize(scope, row, @permission)
  end

  test "sync replaces live bindings and keeps host configuration private", %{scope: scope} do
    install(:account)

    assert {:ok, %{mode: :account, host_managed: false, revision: 1}} =
             Administration.enable(scope, @id, attrs(), 0)

    old = Plugins.Store.get(scope.account.id, @id)
    install(:installation)
    assert {:ok, [row]} = Administration.list(scope)

    assert %{
             mode: :installation,
             host_managed: true,
             revision: nil,
             generation: nil,
             id: nil,
             enabled: true,
             settings: %{},
             secret_slots: [],
             status: :ready
           } = row

    assert {:ok, detail} = Administration.get(scope, @id)
    assert Map.delete(detail, :diagnostics) == row
    assert detail.diagnostics.workers == []
    assert {:error, :host_managed} = Administration.disable(scope, @id, 2)
    assert {:error, :host_managed} = Administration.configure(scope, @id, attrs(), nil)
    assert {:error, :host_managed} = Administration.enable(scope, @id, attrs(), 0)

    assert %{mode: :installation, enabled: true} =
             current = Plugins.Store.get(scope.account.id, @id)

    refute current.generation == old.generation
  end

  for mode <- [:account, :installation] do
    @mode mode
    test "#{mode} filters discovery, dispatches hook sources and rejects revoked queued work", %{
      scope: scope
    } do
      row = install(@mode)
      if @mode == :account, do: assert({:ok, _} = Administration.enable(scope, @id, attrs(), 0))
      assert {:ok, [%{generation: g}]} = Plugins.Surfaces.visible(scope, :api)
      assert {:ok, %{generation: ^g}} = Plugins.Surfaces.read(scope, @id, "read", %{}, :api)
      assert_received {:called, "read"}
      assert {:ok, _} = Plugins.Surfaces.write(scope, @id, "write", g, %{}, :api)
      assert_received {:called, "write"}
      assert {:ok, ref} = Access.authorize(scope, row, @permission)

      assert {:ok, _} = Bootstrap.prepare(Repo, QueuedWrite.__pgflow_definition__())
      on_exit(fn -> PgFlow.delete_flow("plugin_access_test") end)
      input = %{"user" => scope.user.id, "account" => scope.account.id, "generation" => g}
      assert {:ok, id} = PgFlow.enqueue(QueuedWrite, input)
      assert {:ok, run} = PgFlow.get_run(id)
      attempt = fn -> QueuedWrite.perform(run.input, %{run_id: id, attempt: 1}) end
      assert {:ok, _} = attempt.()
      assert_received {:called, "write"}
      assert {:ok, _} = Authorization.set_account_permissions(scope.account, :custom, [])
      refute Access.current?(ref)
      assert {:error, :unauthorized} = attempt.()
      assert {:ok, []} = Plugins.Surfaces.visible(scope, :api)
      assert {:error, :unauthorized} = Plugins.Surfaces.write(scope, @id, "write", g, %{}, :api)
      refute_received {:called, _}
    end

    test "#{mode} rechecks suspended accounts", %{scope: scope} do
      row = install(@mode)
      if @mode == :account, do: assert({:ok, _} = Administration.enable(scope, @id, attrs(), 0))
      assert {:ok, ref} = Access.authorize(scope, row, @permission)
      Repo.update!(Ecto.Changeset.change(scope.account, status: :suspended))
      refute Access.current?(ref)
      assert {:error, _} = Plugins.Surfaces.read(scope, @id, "read", %{}, :api)
    end
  end

  defp native(tool) do
    Process.put(:extra, [
      %{kind: :permission_feature, key: "native", capability: nil, options: %{module: Feature}},
      %{kind: :mcp_component, key: "native", capability: "view", options: %{module: tool}}
    ])
  end

  test "rejects malformed contributions, unknown grants and duplicate host tools before publication" do
    old = Plugins.catalog()
    native(Duplicate)
    assert_raise ArgumentError, ~r/duplicate.*whoami/, fn -> install(:account) end
    native(Tools)
    Process.put(:extra, tl(Process.get(:extra)))
    assert_raise ArgumentError, ~r/native:read/, fn -> install(:account) end
    native(Feature)
    assert_raise ArgumentError, ~r/mcp_component/, fn -> install(:account) end
    assert Plugins.catalog() == old
  end

  for mode <- [:account, :installation] do
    @mode mode
    test "#{mode} native MCP tools reauthorize discovery and invocation after revocation", %{
      scope: scope
    } do
      native(Tools)
      install(@mode)
      assert Feature in Authorization.Catalog.features()
      assert Tools in MCP.components()
      assert {:ok, rules} = Policy.build(MCP.server(), :account, MCP.components())
      assert Map.has_key?(rules, "whoami")
      old = Policy.rules()
      on_exit(fn -> Policy.store(old) end)
      Policy.store(rules)
      ctx = %MCP.Context{scope: scope, oauth_scopes: ["mcp:read"]}
      assert {:ok, state} = CompositeServer.init({MCP.server(), [Tools]})
      select = fn -> MCP.Catalog.select(state.catalog.tools, [], rules, ctx, %{}) end

      request = %Arbor.MCP.Server.RequestContext{
        method: "tools/call",
        request_id: 1,
        request?: true,
        era: :legacy,
        application_context: ctx
      }

      invoke = fn ->
        Arbor.MCP.Server.Context.with_context(request, fn ->
          CompositeServer.handle_call_tool("native_read", %{}, state)
        end)
      end

      if @mode == :account do
        refute Policy.callable?(rules, "native_read", ctx)
        assert {:ok, _} = Administration.enable(scope, @id, attrs(), 0)
      end

      assert {:ok, %{tools: tools}} = select.()
      assert Enum.any?(tools, &(&1.name == "native_read"))
      assert {:ok, _, _} = invoke.()
      assert_received :native_read

      if @mode == :account do
        TestEnv.put_env_on_exit(:goodbase, :extra_mcp_middleware, cycle: __MODULE__)
        assert {:error, _, _} = invoke.()
        refute_received :native_read
      end

      assert {:ok, _} = Authorization.set_account_permissions(scope.account, :custom, [])
      assert {:ok, %{tools: tools}} = select.()
      refute Enum.any?(tools, &(&1.name == "native_read"))
      refute Enum.any?(MCP.tools(scope), &(&1.name == "native_read"))
      assert {:error, _, _} = invoke.()
      refute_received :native_read
    end
  end

  test "native MCP write tools run in a permission transaction and enforce scopes, resources and prompts",
       %{scope: scope} do
    native(Tools)
    install(:account)
    assert {:ok, rules} = Policy.build(MCP.server(), :account, MCP.components())
    old = Policy.rules()
    on_exit(fn -> Policy.store(old) end)
    Policy.store(rules)
    assert {:ok, state} = CompositeServer.init({MCP.server(), [Tools]})

    with_ctx = fn scopes, fun ->
      request = %Arbor.MCP.Server.RequestContext{
        method: "tools/call",
        request_id: 1,
        request?: true,
        era: :legacy,
        application_context: %MCP.Context{scope: scope, oauth_scopes: scopes}
      }

      Arbor.MCP.Server.Context.with_context(request, fun)
    end

    # Disabled account plugin denies resource and prompt reads
    assert {:error, _, _} =
             with_ctx.(["mcp:read"], fn ->
               CompositeServer.handle_read_resource("native://item", state)
             end)

    assert {:error, _, _} =
             with_ctx.(["mcp:read"], fn ->
               CompositeServer.handle_get_prompt("native_prompt", %{}, state)
             end)

    assert {:ok, _} = Administration.enable(scope, @id, attrs(), 0)

    # Missing OAuth scope fails closed even when plugin is enabled
    assert {:error, _, _} =
             with_ctx.([], fn ->
               CompositeServer.handle_call_tool("native_read", %{}, state)
             end)

    assert {:error, _, _} =
             with_ctx.(["mcp:read"], fn ->
               CompositeServer.handle_call_tool("native_write", %{}, state)
             end)

    refute_received {:native_write, _}

    # Write tool runs inside a managed permission transaction
    assert {:ok, _, _} =
             with_ctx.(["mcp:write"], fn ->
               CompositeServer.handle_call_tool("native_write", %{}, state)
             end)

    assert_received {:native_write, true}

    write = fn args ->
      with_ctx.(["mcp:write"], fn ->
        CompositeServer.handle_call_tool("native_write", args, state)
      end)
    end

    committed = scope.account.name <> "!"
    assert Repo.reload!(scope.account).name == committed
    assert {:ok, %{isError: true}, _} = write.(%{"fail" => true})
    assert_received {:native_write, true}
    refute_received {:native_write, _}
    assert Repo.reload!(scope.account).name == committed

    assert {:ok, %{isError: true} = error, _} = write.(%{"retry" => true})
    refute Map.has_key?(error, :plugin_write_retry)
    assert_received {:native_write, true}
    assert_received {:native_write, true}
    refute_received {:native_write, _}
    assert Repo.reload!(scope.account).name == committed

    # Resource and prompt succeed while enabled, then fail after permission revocation
    assert {:ok, _, _} =
             with_ctx.(["mcp:read"], fn ->
               CompositeServer.handle_read_resource("native://item", state)
             end)

    assert {:ok, _, _} =
             with_ctx.(["mcp:read"], fn ->
               CompositeServer.handle_get_prompt("native_prompt", %{}, state)
             end)

    TestEnv.put_env_on_exit(:goodbase, :extra_mcp_middleware, cycle: __MODULE__)
    assert {:error, _, _} = write.(%{})
    refute_received {:native_write, _}

    assert {:ok, _} = Authorization.set_account_permissions(scope.account, :custom, [])

    assert {:error, _, _} =
             with_ctx.(["mcp:read"], fn ->
               CompositeServer.handle_read_resource("native://item", state)
             end)

    assert {:error, _, _} =
             with_ctx.(["mcp:read"], fn ->
               CompositeServer.handle_get_prompt("native_prompt", %{}, state)
             end)
  end

  test "diagnostics treats a ready installation-mode provider as unblocked", %{scope: scope} do
    defmodule InstProvider do
      def manifest,
        do: %{
          "format" => 1,
          "id" => "test.provider",
          "version" => "1.0.0",
          "host_api" => "~> 1.0",
          "requires" => [],
          "handlers" => [],
          "services" => [],
          "schema" => nil
        }

      def handle(_, _, _, _), do: :ok
    end

    defmodule DependentPlugin do
      def manifest,
        do: %{
          "format" => 1,
          "id" => "test.dependent",
          "version" => "1.0.0",
          "host_api" => "~> 1.0",
          "requires" => [%{"id" => "test.provider", "version" => "~> 1.0"}],
          "handlers" => [],
          "services" => [],
          "schema" => nil
        }

      def handle(_, _, _, _), do: :ok
    end

    :ok = Application.unload(:access_fixture)

    :ok =
      :application.load(
        {:application, :access_fixture,
         [
           vsn: ~c"1.0.0",
           modules: [__MODULE__, Feature, Tools, Duplicate, InstProvider, DependentPlugin]
         ]}
      )

    Application.put_env(:goodbase, Plugins,
      admitted: [
        %{
          id: "test.provider",
          app: :access_fixture,
          entry: InstProvider,
          grants: [],
          activation: :installation,
          allowed_kinds: []
        },
        %{
          id: "test.dependent",
          app: :access_fixture,
          entry: DependentPlugin,
          grants: [],
          activation: :account,
          allowed_kinds: []
        }
      ],
      registration_validators: []
    )

    Hooks.validate!()
    {:ok, _} = Plugins.Host.sync()

    dep_attrs = %{
      contract_id: Plugins.catalog().activation["test.dependent"].contract_id,
      settings_version: 1,
      settings: %{},
      secret_refs: %{},
      capabilities: []
    }

    assert {:ok, _} = Administration.enable(scope, "test.dependent", dep_attrs, 0)
    assert {:ok, detail} = Plugins.Diagnostics.fetch(scope, "test.dependent")
    assert detail.diagnostics.dependencies.blocked_by == []
  end

  test "installed references expire on a contract change and fail closed on missing schema", %{
    scope: scope
  } do
    row = install(:installation)
    assert {:ok, ref} = Access.authorize(scope, row, @permission)
    Process.put(:version, 2)
    assert ^row = install(:installation)
    refute Access.current?(ref)
    assert {:ok, new_ref} = Access.authorize(scope, row, @permission)
    runtime = Hooks.runtime()
    schema = %{prefix: "missing_access_schema", label: "access", target: 1}
    :persistent_term.put(Hooks, put_in(runtime.plugins.by_id[@id].schema, schema))
    refute Access.current?(new_ref)
  end
end

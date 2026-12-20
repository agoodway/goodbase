defmodule GoodBase.Hooks.RuleEngineTest do
  use ExUnit.Case, async: false
  import GoodBase.AuthorizationFixtures
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Hooks, Repo, ServiceAccounts, TestEnv}

  alias GoodBase.Hooks.{
    Context,
    Definition,
    DeliverJob,
    DeliveryAdapter,
    Handler,
    Live,
    RuleEngine,
    Runtime
  }

  alias GoodBase.Hooks.RuleEngine.{Adapter, Choices, Delivery}
  alias GoodBase.HooksFixtures.CommerceSource
  alias GoodBase.Plugins.{Activation, Administration}
  @order "commerce.order.completed"
  @cart "commerce.cart.total"
  @slot "commerce.shipping.method"
  @write "commerce.order.write"
  @plugin "acme.loyalty"
  @attrs %{
    contract_id: "v1",
    settings_version: 1,
    settings: %{},
    secret_refs: %{},
    capabilities: ~w(award discount)
  }

  def hooks,
    do: [
      %Definition{
        key: @write,
        version: 1,
        kind: :action,
        scope: :account,
        input: %{},
        consumers: [:rule]
      },
      %Definition{
        key: @slot,
        version: 1,
        kind: :resolve,
        scope: :account,
        input: %{},
        output: %{"price" => :integer},
        consumers: [:rule, :plugin]
      }
      | CommerceSource.hooks()
    ]

  def entries do
    entry = %{
      contract_id: "v1",
      settings_version: 1,
      settings: %{},
      secret_slots: %{},
      grants: %{},
      dependencies: %{},
      overrides: %{"ship" => @slot},
      capabilities: ~w(award discount ship),
      live: [],
      workers: %{}
    }

    %{@plugin => entry, "acme.settings" => %{entry | capabilities: ["read"], overrides: %{}}}
  end

  def ready?(_, id), do: Process.get(:unavailable) != id

  defp choice(key, id, kind, mode) do
    plugin = key in [@cart, @order]

    h = %Handler{
      key: key,
      id: id,
      kind: kind,
      version: 1,
      mode: mode,
      action_provider: if(plugin, do: @plugin, else: :host),
      capabilities: if(plugin, do: [{key, {:plugin, @plugin}, id}], else: [])
    }

    %{handler: h, module: __MODULE__, configure: ["members:view"], inputs: %{}, fields: %{}}
  end

  defp choices do
    total = %{type: :integer, source: "total_cents", predicate: true}

    award =
      Map.merge(choice(@order, "award", :emit, :durable), %{
        permission: "members:view",
        resolver: :loyalty,
        effect: :local_receipt,
        fields: %{
          "total" => total,
          "order.id" => %{type: :string, source: "order_id", mapping: true, durable: true}
        },
        inputs: %{
          "order_id" => %{type: :string, from: ["order.id"]},
          "points" => %{type: :integer, min: 1, max: 100, literal: true, preview: true}
        }
      })

    [
      put_in(award, [:handler, Access.key(:capabilities)], [
        {@order, {:plugin, "acme.settings"}, "read"},
        {@order, {:plugin, @plugin}, "award"}
      ]),
      %{choice(@cart, "discount", :filter, :sync) | fields: %{"total" => total}},
      choice(@slot, "shipping", :resolve, :override),
      Map.merge(choice(@write, "record", :action, :sync), %{
        permission: "members:view",
        independent: true
      })
    ]
  end

  defp doc(key \\ @order) do
    {kind, id, provider, inputs} =
      case key do
        @order ->
          {"action", "award", @plugin,
           %{"order_id" => %{"field" => "order.id"}, "points" => %{"literal" => 10}}}

        @cart ->
          {"filter", "discount", @plugin, %{}}

        @write ->
          {"action", "record", "host", %{}}

        @slot ->
          {"override", "shipping", "host", %{}}
      end

    %{
      "format" => 1,
      "priority" => 20,
      "hook" => key,
      "hook_version" => 1,
      "when" =>
        if(key == @order,
          do: %{"field" => "total", "op" => "gte", "value" => 5000},
          else: %{"always" => true}
        ),
      "then" => %{
        "kind" => kind,
        "key" => id,
        "version" => 1,
        "provider" => provider,
        "inputs" => inputs
      }
    }
  end

  def grant(ctx, _),
    do: {:ok, {:membership, ctx.scope.account_user.id}, ctx.scope.account_user.id}

  def resolve_execution(ref) do
    case Repo.query!("SELECT account,user_id,order_id FROM rule_grants WHERE membership=$1", [ref]).rows do
      [[a, u, o]] ->
        {:ok,
         %{
           account_id: a,
           user_id: u,
           principal: {:membership, ref},
           grant_id: ref,
           generation: 1,
           ceiling: ["members:view"],
           purpose: "award",
           constraints: %{order: o}
         }}

      [] ->
        {:error, :unauthorized}
    end
  end

  def authorize_resource(_, "members:view", %{action: "award", inputs: %{"order_id" => o}}, %{
        order: o
      }),
      do: :ok

  def authorize_resource(_, _, _, _), do: {:error, :unauthorized}

  def execute(scope, _, %{rule_id: id}) do
    Repo.query!("INSERT INTO rule_credits VALUES ($1,$2,1)", [scope.account.id, id])
    if Process.get(:reject) == id, do: {:error, :failed}, else: :ok
  end

  def execute(%{execution: %{}} = scope, %{"points" => points}, %{effect_key: key}) do
    result =
      Repo.query!("INSERT INTO rule_credits VALUES ($1,$2,$3) ON CONFLICT DO NOTHING", [
        scope.account.id,
        key,
        points
      ])

    cond do
      Process.get(:reenter) -> nested_emit(scope)
      Process.get(:fail) -> {:error, :temporary}
      result.num_rows == 0 -> {:error, :duplicate}
      true -> :ok
    end
  end

  def execute(_, _, %{"total_cents" => n}), do: {:ok, %{"total_cents" => div(n * 9, 10)}}
  def execute(_, _, _), do: {:ok, %{"price" => 42}}

  defp nested_emit(scope) do
    case Hooks.emit(Context.account!(scope), @order, %{"order_id" => "one", "total_cents" => 5000}) do
      {:error, %Hooks.Error{reason: :cycle}} -> {:error, {:reject, :invalid}}
      result -> result
    end
  end

  setup do
    Sandbox.mode(Repo, :auto)
    old = Hooks.runtime()

    on_exit(fn ->
      :persistent_term.put(Hooks, old)
      Sandbox.mode(Repo, :manual)
    end)

    Enum.each(Live.children(), &start_supervised!/1)
    TestEnv.put_env_on_exit(:goodbase, Activation, catalog: __MODULE__, rules: RuleEngine)

    TestEnv.put_env_on_exit(
      :goodbase,
      ServiceAccounts,
      Application.get_env(:goodbase, ServiceAccounts, [])
    )

    TestEnv.merge_keyword_env(:goodbase, ServiceAccounts, resolvers: [loyalty: __MODULE__])

    rt =
      Runtime.build!(
        sources: [__MODULE__],
        activation: {Activation, nil},
        rules: {Adapter, Adapter.build!(choices())},
        delivery: {DeliveryAdapter, [with_effect: &Delivery.with_effect/3]}
      )

    :persistent_term.put(Hooks, rt)

    Repo.query!(
      "CREATE TABLE rule_grants(membership text primary key,account text,user_id text,order_id text)"
    )

    Repo.query!("CREATE TABLE rule_credits(account text,effect text primary key,points integer)")
    on_exit(fn -> Repo.query!("DROP TABLE rule_grants,rule_credits") end)
    a = owner()
    b = owner()
    assert {:ok, _} = Activation.enable(a, "acme.settings", %{@attrs | capabilities: ["read"]}, 0)
    on_exit(fn -> Enum.each([a, b], &cleanup_runs/1) end)

    Repo.query!("INSERT INTO rule_grants VALUES ($1,$2,$3,'one')", [
      a.account_user.id,
      a.account.id,
      a.user.id
    ])

    %{a: a, b: b}
  end

  defp cleanup_runs(s) do
    rows =
      Repo.query!(
        "SELECT run_id FROM pgflow.runs WHERE flow_slug='hooks_deliver' AND input->'context'->>'account_id'=$1",
        [s.account.id]
      ).rows

    for [id] <- rows do
      Repo.query!("DELETE FROM pgmq.q_hooks_deliver WHERE message->>'run_id'=$1::uuid::text", [id])

      Repo.query!("DELETE FROM pgflow.step_tasks WHERE run_id=$1", [id])
      Repo.query!("DELETE FROM pgflow.step_states WHERE run_id=$1", [id])
      Repo.query!("DELETE FROM pgflow.runs WHERE run_id=$1", [id])
    end
  end

  defp owner do
    %{user: u, account: a} = member_with_template_role("owner")

    on_exit(fn ->
      Repo.delete!(a)
      Repo.delete!(u)
    end)

    account_scope_fixture(u, a)
  end

  defp enable(s, key) do
    assert {:ok, r} = RuleEngine.create(s, doc(key))
    assert {:ok, enabled} = RuleEngine.set_enabled(s, r.id, 1, true)
    enabled
  end

  defp runs(s),
    do:
      Repo.query!(
        "SELECT input FROM pgflow.runs WHERE flow_slug='hooks_deliver' AND input->'context'->>'account_id'=$1",
        [s.account.id]
      ).rows

  defp emit(s, n \\ 5000),
    do:
      Repo.transact(fn ->
        with :ok <-
               Hooks.emit(Context.account!(s), @order, %{"total_cents" => n, "order_id" => "one"}),
             do: {:ok, :done}
      end)

  defp attempt(input), do: DeliverJob.run(input, %{run_id: Ecto.UUID.generate(), attempt: 1})
  defp credits, do: Repo.query!("SELECT points FROM rule_credits").rows

  defmodule Retired do
    def choices, do: []
  end

  test "retiring the last registered choice blocks dispatch of an enabled rule", %{a: a} do
    enable(a, @write)

    for {explicit, extra} <- [{[Retired], false}, {[], Retired}] do
      TestEnv.put_env_on_exit(:goodbase, :extra_rule_providers, shop: extra)

      TestEnv.put_env_on_exit(:goodbase, Hooks,
        sources: [__MODULE__],
        rule_providers: explicit,
        delivery: {DeliveryAdapter, []}
      )

      Hooks.validate!()

      assert {:error, %{code: :selection_failed, reason: :incompatible}} =
               Repo.transact(fn ->
                 with :ok <- Hooks.action(Context.account!(a), @write, %{}), do: {:ok, :done}
               end)
    end
  end

  test "an unready dependency only affects rules that need it", %{a: a} do
    assert {:ok, _} = Activation.enable(a, @plugin, @attrs, 0)
    enable(a, @order)
    cart = enable(a, @cart)
    Process.put(:unavailable, "acme.settings")

    assert {:ok, rows} = RuleEngine.list(a)
    assert Enum.find(rows, &(&1.id == cart.id)) == cart
    assert Enum.find(rows, &(&1.hook_key == @order)).status != :ready
    assert {:ok, %{enabled: false}} = RuleEngine.set_enabled(a, cart.id, cart.revision, false)
  end

  test "account-only award, pure preview, outer rollback, retry and lost ack", %{a: a, b: b} do
    assert {:ok, _} = Activation.enable(a, @plugin, @attrs, 0)
    r = enable(a, @order)
    assert {:error, :not_found} = RuleEngine.fetch(b, r.id)
    assert {:error, :unauthorized} = RuleEngine.list(%{a | impersonator: a.user}, @order)

    assert {:ok,
            %{
              rules: [
                %{matched: true, plan: %{inputs: %{"points" => 10}, redacted: ["order_id"]}}
              ]
            }} =
             RuleEngine.preview(a, %{id: r.id, revision: 2, document: doc()}, %{
               "total" => 5000,
               "order.id" => "one"
             })

    assert [] == runs(a)
    assert {:ok, :done} = emit(b)
    assert [] == runs(b)
    assert {:ok, :done} = emit(a, 4999)
    assert [] == runs(a)

    assert {:error, :abort} =
             Repo.transact(fn ->
               assert {:ok, :done} = emit(a)
               assert [[_]] = runs(a)
               {:error, :abort}
             end)

    assert [] == runs(a)
    assert {:ok, :done} = emit(a)
    assert [[input]] = runs(a)
    Process.put(:fail, true)
    assert_raise RuntimeError, fn -> attempt(input) end
    assert [] == credits()
    Process.delete(:fail)
    assert %{"outcome" => "ok"} = attempt(input)
    assert %{"outcome" => "duplicate"} = attempt(input)
    assert [[10]] == credits()
  end

  test "diagnostics isolate account, permissions, current rule revision and failure code", %{
    a: a,
    b: b
  } do
    {:ok, row} = Activation.enable(a, @plugin, @attrs, 0)
    {:ok, _} = Activation.enable(b, @plugin, @attrs, 0)
    rule = enable(a, @order)
    assert {:ok, :done} = emit(a)
    [[input]] = runs(a)
    Process.put(:fail, true)
    assert_raise RuntimeError, fn -> attempt(input) end
    Process.delete(:fail)
    assert %{"outcome" => "ok"} = attempt(input)

    assert {:ok, status} = Administration.diagnostics(a, @plugin, 1, row.generation)
    assert [%{revision: 2, status: :ready} = summary] = status.rules
    assert summary.id == rule.id

    assert %{applied: 1, retries: 1, last_failure: %{code: "retry", at: %NaiveDateTime{}}} =
             status.deliveries

    assert {:ok,
            %{
              diagnostics: %{
                rules: [^summary],
                deliveries: %{applied: 0, retries: 0, last_failure: nil}
              }
            }} =
             Administration.get(a, "acme.settings")

    refute inspect(status) =~ "order_id"
    refute inspect(status) =~ a.account_user.id

    assert {:ok, %{diagnostics: %{rules: [], deliveries: %{applied: 0, last_failure: nil}}}} =
             Administration.get(b, @plugin)

    assert {:error, :stale} = Administration.diagnostics(b, @plugin, 1, row.generation)
    assert {:error, :stale} = Administration.diagnostics(a, @plugin, 0, row.generation)
    assert {:error, :unauthorized} = Administration.get(%{b | account: a.account}, @plugin)

    for grants <- [["plugins:view"], ["plugins:view", "hooks:manage_rules"]] do
      assert {:ok, _} = GoodBase.Authorization.set_account_permissions(a.account, :custom, grants)

      assert {:ok,
              %{
                rules: :restricted,
                deliveries: %{includes_rules: false, applied: 0, retries: 0, last_failure: nil}
              }} =
               Administration.diagnostics(a, @plugin, 1, row.generation)
    end

    assert {:ok, _} = GoodBase.Authorization.set_account_permissions(a.account, :all)
    assert {:ok, _} = RuleEngine.replace(a, rule.id, 2, doc())
    assert %{"reason" => "stale"} = attempt(input)

    assert {:ok,
            %{rules: [%{revision: 3}], deliveries: %{applied: 0, retries: 0, last_failure: nil}}} =
             Administration.diagnostics(a, @plugin, 1, row.generation)

    Repo.delete!(a.account_user)
    assert {:error, :unauthorized} = Administration.diagnostics(a, @plugin, 1, row.generation)
  end

  test "revoked grant and stale work cannot credit", %{a: a} do
    assert {:ok, _} = Activation.enable(a, @plugin, @attrs, 0)
    r = enable(a, @order)
    assert {:ok, :done} = emit(a)
    [[input]] = runs(a)
    Repo.query!("DELETE FROM rule_grants")
    assert %{"reason" => "forbidden"} = attempt(input)

    assert {:ok,
            %{diagnostics: %{deliveries: %{rejected: 1, last_failure: %{code: "forbidden"}}}}} =
             Administration.get(a, @plugin)

    assert {:error, _} = emit(a)
    assert {:ok, _} = RuleEngine.replace(a, r.id, 2, doc())
    assert %{"reason" => "stale"} = attempt(input)
    assert [] == credits()
  end

  test "generation changes suspend discounts and queued credits", %{a: a, b: b} do
    assert {:ok, _} = Activation.enable(a, @plugin, @attrs, 0)
    r = enable(a, @cart)
    enable(a, @order)
    assert {:ok, :done} = emit(a)
    [[input]] = runs(a)

    cart = fn s, n ->
      Hooks.filter(Context.account!(s), @cart, %{"subtotal_cents" => n, "total_cents" => n})
    end

    assert {:ok, %{"total_cents" => 900}} = cart.(a, 1000)
    assert {:ok, %{"total_cents" => 1800}} = cart.(a, 2000)
    assert {:ok, %{"total_cents" => 1000}} = cart.(b, 1000)
    assert {:ok, _} = Activation.disable(a, @plugin, 1)
    assert {:ok, %{status: :inactive}} = RuleEngine.fetch(a, r.id)
    assert {:ok, _} = Activation.enable(a, @plugin, @attrs, 2)
    assert {:ok, %{status: :stale_binding}} = RuleEngine.fetch(a, r.id)
    assert {:ok, %{"total_cents" => 1000}} = cart.(a, 1000)
    assert %{"reason" => "stale"} = attempt(input)
    assert [] == credits()
  end

  test "concurrent edits and plugin reservations each have one winner", %{a: a} do
    {:ok, r} = RuleEngine.create(a, doc(@slot))
    edits = for _ <- 1..2, do: Task.async(fn -> RuleEngine.replace(a, r.id, 1, doc(@slot)) end)

    assert [{:error, :stale_revision}, {:ok, %{revision: 2}}] =
             Enum.map(edits, &Task.await/1) |> Enum.sort()

    first = Task.async(fn -> RuleEngine.set_enabled(a, r.id, 2, true) end)

    second =
      Task.async(fn -> Activation.enable(a, @plugin, %{@attrs | capabilities: ["ship"]}, 0) end)

    assert [{:error, :conflict}, {:ok, _}] = Enum.sort([Task.await(first), Task.await(second)])
  end

  test "current ceilings hide configuration while preserving recovery", %{a: a, b: b} do
    r = enable(a, @slot)

    assert {:error, :not_found} =
             RuleEngine.preview(b, %{id: r.id, revision: 2, document: doc(@slot)}, %{})

    assert {:error, :not_found} = RuleEngine.replace(b, r.id, 2, doc(@slot))
    assert {:error, :unauthorized} = RuleEngine.catalog(%{a | account_user: b.account_user})

    assert {:ok, _} =
             GoodBase.Authorization.set_account_permissions(a.account, :custom, [
               "hooks:manage_rules"
             ])

    assert {:ok, []} = RuleEngine.catalog(a)
    assert {:ok, summary} = RuleEngine.fetch(a, r.id)
    refute Map.has_key?(summary, :definition)
    assert {:error, :unauthorized} = RuleEngine.replace(a, r.id, 2, doc(@slot))
    assert {:ok, %{revision: 3}} = RuleEngine.set_enabled(a, r.id, 2, false)
    assert {:ok, _} = RuleEngine.delete(a, r.id, 3)
    assert {:error, :not_found} = RuleEngine.fetch(a, r.id)

    assert {:ok, _} =
             GoodBase.Authorization.set_account_permissions(a.account, :custom, ["members:view"])

    assert {:error, :unauthorized} = RuleEngine.catalog(%{a | owner?: true})
  end

  test "re-enable never resurrects old work or permits duplicate registration", %{a: a} do
    assert {:ok, _} = Activation.enable(a, @plugin, @attrs, 0)
    r = enable(a, @order)
    {:ok, other} = RuleEngine.create(a, doc())
    assert {:error, :conflict} = RuleEngine.set_enabled(a, other.id, 1, true)
    assert {:ok, :done} = emit(a)
    [[input]] = runs(a)
    assert {:ok, _} = RuleEngine.set_enabled(a, r.id, 2, false)
    assert {:ok, _} = RuleEngine.set_enabled(a, r.id, 3, true)
    assert %{"reason" => "stale"} = attempt(input)
    assert [] == credits()
  end

  test "each capability keeps its positional generation and resource ownership is rechecked", %{
    a: a
  } do
    assert {:ok, _} = Activation.enable(a, @plugin, @attrs, 0)
    enable(a, @order)
    assert {:ok, :done} = emit(a)
    [[input]] = runs(a)

    assert [%{"plugin_id" => "acme.settings"}, %{"plugin_id" => @plugin}] =
             input["target"]["rule"]["bindings"]

    Repo.query!("UPDATE rule_grants SET order_id='other'")
    assert %{"reason" => "forbidden"} = attempt(input)
    Repo.query!("UPDATE rule_grants SET order_id='one'")
    assert {:ok, _} = Activation.disable(a, "acme.settings", 1)
    assert %{"reason" => "stale"} = attempt(input)
    assert [] == credits()
  end

  test "a later filter sees the current accumulator and preview marks it indeterminate", %{a: a} do
    assert {:ok, _} = Activation.enable(a, @plugin, @attrs, 0)
    enable(a, @cart)

    later =
      doc(@cart)
      |> Map.put("priority", 50)
      |> Map.put("when", %{"field" => "total", "op" => "eq", "value" => 900})

    assert {:ok, %{rules: [%{matched: true}, %{matched: :indeterminate}]}} =
             RuleEngine.preview(a, %{document: later}, %{"total" => 1000})

    assert {:ok, r} = RuleEngine.create(a, later)
    assert {:ok, _} = RuleEngine.set_enabled(a, r.id, 1, true)

    assert {:ok, %{"total_cents" => 810}} =
             Hooks.filter(Context.account!(a), @cart, %{
               "subtotal_cents" => 1000,
               "total_cents" => 1000
             })
  end

  test "a failed second rule action rolls back the earlier write", %{a: a} do
    enable(a, @write)
    {:ok, row} = RuleEngine.create(a, Map.put(doc(@write), "priority", 30))
    {:ok, _} = RuleEngine.set_enabled(a, row.id, 1, true)
    Process.put(:reject, row.id)

    action = fn ->
      Repo.transact(fn ->
        with :ok <- Hooks.action(Context.account!(a), @write, %{}), do: {:ok, :done}
      end)
    end

    assert {:error, _} = action.()
    assert [] == credits()
    Process.delete(:reject)
    assert {:ok, :done} = action.()
    assert [[1], [1]] == credits()
  end

  test "plugin extension checks provider and exact host action version" do
    TestEnv.put_env_on_exit(:goodbase, Hooks, rules: Hooks.runtime().rules)
    entry = %{"hook" => @order, "id" => "award", "version" => 1}
    assert [%{"hook_version" => 1}] = Choices.validate!(@plugin, [entry])
    assert_raise MatchError, fn -> Choices.validate!("acme.other", [entry]) end
    assert_raise MatchError, fn -> Choices.validate!(@plugin, [%{entry | "version" => 2}]) end
  end

  test "a durable retry resumes its frame and cannot schedule itself", %{a: a} do
    assert {:ok, _} = Activation.enable(a, @plugin, @attrs, 0)
    enable(a, @order)
    assert {:ok, :done} = emit(a)
    [[input]] = runs(a)
    Process.put(:reenter, true)
    assert %{"reason" => "invalid"} = attempt(input)
    assert [] == credits()
    assert [[^input]] = runs(a)
  end
end

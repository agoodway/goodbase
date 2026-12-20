defmodule GoodBaseWeb.PluginRulesLiveTest do
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AuthorizationFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.Authorization.RolePermission
  alias GoodBase.Hooks
  alias GoodBase.Hooks.{DeliveryAdapter, Handler, RuleEngine}
  alias GoodBase.Hooks.RuleEngine.Rule
  alias GoodBase.HooksFixtures.CommerceSource
  alias GoodBase.Plugins.Binding
  alias GoodBase.{Repo, TestEnv}

  @order "commerce.order.completed"
  @manage "hooks:manage_rules"
  @predicate %{"field" => "total", "op" => "gt", "value" => 0}

  def choices do
    [
      %{
        handler: %Handler{key: @order, id: "award", kind: :emit, version: 1, mode: :durable},
        module: __MODULE__,
        configure: ["members:view"],
        permission: "members:view",
        resolver: :loyalty,
        effect: :local_receipt,
        fields: %{
          "total" => %{type: :integer, source: "total_cents", predicate: true},
          "order.id" => %{type: :string, source: "order_id", mapping: true, durable: true}
        },
        inputs: %{
          "order_id" => %{type: :string, from: ["order.id"]},
          "points-value" => %{type: :string, literal: true, required: false},
          "points" => %{type: :integer, min: 1, max: 100, literal: true, preview: true}
        }
      }
    ]
  end

  def grant(_, _), do: send(__MODULE__, :grant)
  def execute(_, _, _), do: send(__MODULE__, :execute)

  setup %{conn: conn} do
    Process.register(self(), __MODULE__)

    %{user: user, account: account, role: role} =
      member_with_custom_role(permissions: [@manage, "members:view"])

    scope = account_scope_fixture(user, account)
    old = Hooks.runtime()
    on_exit(fn -> :persistent_term.put(Hooks, old) end)

    TestEnv.put_env_on_exit(:goodbase, Hooks,
      sources: [CommerceSource],
      rule_providers: [__MODULE__],
      delivery: {DeliveryAdapter, []}
    )

    Hooks.validate!()

    %{
      conn: log_in_user(conn, user),
      scope: scope,
      role: role,
      old: old,
      index: "/dashboard/accounts/#{account.slug}/plugin-rules"
    }
  end

  defp draft(ctx) do
    {:ok, view, _} = live(ctx.conn, ctx.index <> "/new")
    change(view, %{"hook" => @order})
    change(view, %{"action" => "award"})

    change(view, %{
      "/when" => "field:total",
      "/then/inputs/order_id" => "field:order.id",
      "/then/inputs/points" => "literal"
    })

    change(view, %{"/when/op" => "gt", "/when/value/0" => "0", "/then/inputs/points/value" => "9"})

    view
  end

  defp change(view, attrs), do: view |> form("#rule-form", rule_secret: attrs) |> render_change()

  defp submit(view, button, attrs \\ %{}) do
    view |> form("#rule-form", rule_secret: attrs) |> put_submitter(button) |> render_submit()
  end

  defp saved(ctx) do
    view = draft(ctx)
    submit(view, "#save-rule")
    assert_redirect(view, ctx.index)
    {:ok, [rule]} = RuleEngine.list(ctx.scope)
    rule
  end

  defp revoke(role, permission) do
    Repo.get_by!(RolePermission, role_id: role.id, permission: permission) |> Repo.delete!()
  end

  test "independent navigation, typed validation, synthetic preview and disabled persistence",
       ctx do
    {:ok, index, _} = live(ctx.conn, ctx.index)
    assert has_element?(index, "a[href='#{ctx.index}']", "Rules")
    refute has_element?(index, "a[href$='/plugins']", "Plugins")
    view = draft(ctx)
    refute has_element?(view, "[id='rule:when'] option[value='field:order.id']")
    assert has_element?(view, "#rule-summary", "total is greater than 0")
    change(view, %{"/then/inputs/points/value" => "101"})
    assert has_element?(view, "#rule-errors", "/then/inputs/points")
    assert has_element?(view, "[id='rule:then:inputs:points:value'][aria-invalid=true]")
    assert has_element?(view, "[id='rule:then:inputs:points-value']:not([aria-invalid])")
    submit(view, "#save-rule")
    assert {:ok, []} = RuleEngine.list(ctx.scope)

    submit(view, "#preview-rule", %{
      "/then/inputs/points/value" => "9",
      "/sample/total/value" => "1000",
      "/sample/order.id/value" => "synthetic-only"
    })

    assert has_element?(view, "#rule-preview", "Planned award")
    assert has_element?(view, "#rule-preview", "points = 9")
    assert has_element?(view, "#rule-preview", "order_id withheld")
    refute has_element?(view, "#rule-preview", "synthetic-only")
    refute_received :grant
    refute_received :execute
    assert {:ok, []} = RuleEngine.list(ctx.scope)

    submit(view, "#save-rule")
    assert_redirect(view, ctx.index)
    assert {:ok, [%{enabled: false, revision: 1} = rule]} = RuleEngine.list(ctx.scope)
    assert rule.definition["when"] == @predicate

    assert rule.definition["then"]["inputs"] == %{
             "order_id" => %{"field" => "order.id"},
             "points" => %{"literal" => 9}
           }

    {:ok, edit, _} = live(ctx.conn, "#{ctx.index}/#{rule.id}/edit")
    assert has_element?(edit, "[id='rule:when:op'] option[selected][value=gt]")
    assert has_element?(edit, "[id='rule:when:value:0'][value='0']")
    submit(edit, "#save-rule", %{"priority" => "8"})
    assert_redirect(edit, ctx.index)

    assert {:ok, %{revision: 2, enabled: false, definition: doc}} =
             RuleEngine.fetch(ctx.scope, rule.id)

    assert doc == Map.put(rule.definition, "priority", 8)
  end

  test "revoking management without a socket notification blocks the open form and direct replace",
       ctx do
    rule = saved(ctx)
    {:ok, edit, _} = live(ctx.conn, "#{ctx.index}/#{rule.id}/edit")
    revoke(ctx.role, @manage)
    submit(edit, "#save-rule", %{"/when/value/0" => "123"})
    assert_redirect(edit, "/dashboard/accounts/#{ctx.scope.account.slug}")

    assert {:error, :unauthorized} =
             RuleEngine.replace(
               ctx.scope,
               rule.id,
               rule.revision,
               put_in(rule.definition, ["when", "value"], 123)
             )

    row = Repo.get!(Rule, rule.id)
    assert row.definition == rule.definition
    assert row.revision == rule.revision
    assert {:error, _} = live(ctx.conn, ctx.index)
  end

  test "stale edit and foreign URL cannot replace a rule", ctx do
    rule = saved(ctx)
    path = "#{ctx.index}/#{rule.id}/edit"
    {:ok, edit, _} = live(ctx.conn, path)

    assert {:ok, newer} =
             RuleEngine.replace(ctx.scope, rule.id, 1, Map.put(rule.definition, "priority", 11))

    submit(edit, "#save-rule", %{"priority" => "12"})
    assert_redirect(edit, ctx.index)
    assert {:ok, ^newer} = RuleEngine.fetch(ctx.scope, rule.id)

    other = member_with_template_role("owner")
    conn = log_in_user(build_conn(), other.user)
    index = "/dashboard/accounts/#{other.account.slug}/plugin-rules"
    assert {:error, {:live_redirect, %{to: ^index}}} = live(conn, "#{index}/#{rule.id}/edit")
    {:ok, view, _} = live(conn, index)
    refute has_element?(view, "#rule-#{rule.id}")
  end

  test "configuration loss discards the draft and hides definitions without preventing repair",
       ctx do
    rule = saved(ctx)
    {:ok, edit, _} = live(ctx.conn, "#{ctx.index}/#{rule.id}/edit")
    revoke(ctx.role, "members:view")
    submit(edit, "#preview-rule")
    assert_redirect(edit, ctx.index)
    {:ok, view, _} = live(ctx.conn, ctx.index)
    assert has_element?(view, "#rule-#{rule.id}", "Definition unavailable")
    refute has_element?(view, "#edit-#{rule.id}")
    refute has_element?(view, "#enable-#{rule.id}")
    assert has_element?(view, "#delete-#{rule.id}")
  end

  test "uninstalled actions remain visible for disable and confirmed deletion", ctx do
    rule = saved(ctx)
    {:ok, view, _} = live(ctx.conn, ctx.index)
    view |> element("#enable-#{rule.id}") |> render_click()
    assert_redirect(view, ctx.index)
    assert {:ok, %{status: :ready, revision: 2}} = RuleEngine.fetch(ctx.scope, rule.id)
    :persistent_term.put(Hooks, ctx.old)
    {:ok, view, _} = live(ctx.conn, ctx.index)
    assert has_element?(view, "#rule-#{rule.id}", "Unavailable")
    view |> element("#disable-#{rule.id}") |> render_click()
    assert_redirect(view, ctx.index)
    {:ok, view, _} = live(ctx.conn, ctx.index)
    view |> element("#delete-#{rule.id}") |> render_click()
    assert has_element?(view, "#delete-rule", rule.id)
    assert {:ok, %{revision: 3, enabled: false}} = RuleEngine.fetch(ctx.scope, rule.id)
    view |> element("#delete-rule-confirm") |> render_click()
    assert_redirect(view, ctx.index)
    assert {:error, :not_found} = RuleEngine.fetch(ctx.scope, rule.id)
  end

  test "a priority-only edit preserves nested predicates, membership lists and multiline literals",
       ctx do
    rule = saved(ctx)

    leaves =
      for i <- 1..6, do: %{"field" => "total", "op" => "in", "value" => Enum.to_list(i..(i + 19))}

    predicate = %{"not" => %{"all" => leaves}}

    doc =
      rule.definition
      |> Map.put("when", predicate)
      |> put_in(["then", "inputs", "points-value"], %{"literal" => "one\ntwo"})

    {:ok, _} = RuleEngine.replace(ctx.scope, rule.id, 1, doc)
    {:ok, edit, _} = live(ctx.conn, "#{ctx.index}/#{rule.id}/edit")
    assert has_element?(edit, "textarea[id='rule:then:inputs:points-value:value']")
    submit(edit, "#save-rule", %{"priority" => "10"})
    assert_redirect(edit, ctx.index)
    assert {:ok, updated} = RuleEngine.fetch(ctx.scope, rule.id)
    assert updated.definition == Map.put(doc, "priority", 10)
  end

  test "delete confirmation cannot remove a replacement", ctx do
    rule = saved(ctx)
    {:ok, view, _} = live(ctx.conn, ctx.index)
    view |> element("#delete-#{rule.id}") |> render_click()

    {:ok, newer} =
      RuleEngine.replace(ctx.scope, rule.id, 1, Map.put(rule.definition, "priority", 9))

    view |> element("#delete-rule-confirm") |> render_click()
    assert_redirect(view, ctx.index)
    assert {:ok, ^newer} = RuleEngine.fetch(ctx.scope, rule.id)
  end

  test "a custom runtime keeps standard rules available only for repair", ctx do
    rule = saved(ctx)

    :persistent_term.put(Hooks, %{
      ctx.old
      | rules: {GoodBase.HooksFixtures.FakeRules, %{actions: %{}, rows: %{}}}
    })

    {:ok, view, _} = live(ctx.conn, ctx.index)
    assert has_element?(view, "#delete-#{rule.id}")
    refute has_element?(view, "#edit-#{rule.id}")
    {:ok, new, _} = live(ctx.conn, ctx.index <> "/new")
    refute has_element?(new, "#rule-form")
  end

  test "sensitive sample values use the filtered namespace and invalid samples flag the input",
       ctx do
    view = draft(ctx)
    assert has_element?(view, "[name='rule_secret[/sample/order.id/value]']")

    assert %{"rule_secret" => "[FILTERED]"} =
             Phoenix.Logger.filter_values(%{
               "rule_secret" => %{"/sample/order.id/value" => "sentinel"}
             })

    submit(view, "#preview-rule")
    assert has_element?(view, "[id='rule:sample:total:value'][aria-invalid=true]")
    refute has_element?(view, "#rule-preview")
    change(view, %{"priority" => "1000"})
    assert has_element?(view, "#rule-priority[aria-invalid=true]")
  end

  test "late changes and forged mappings cannot replace current controls", ctx do
    view = draft(ctx)

    [token] =
      view
      |> element("#rule-form [name=layout]")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("value")

    render_submit(view, "submit", %{
      "layout" => token,
      "intent" => "save",
      "rule_secret" => %{"/then/inputs/order_id" => "field:total"}
    })

    assert has_element?(view, "#rule-errors", "/then/inputs/order_id")
    assert {:ok, []} = RuleEngine.list(ctx.scope)

    change(view, %{"/then/inputs/order_id" => "field:order.id", "/when" => "always"})
    refute has_element?(view, "[id='rule:when:value:0']")

    render_change(view, "validate", %{
      "layout" => token,
      "rule_secret" => %{"/when" => "field:total"}
    })

    assert has_element?(view, "#rule-summary", "no condition")
    change(view, %{"hook" => ""})
    refute has_element?(view, "#save-rule")
    refute has_element?(view, "[id='rule:then:inputs:points:value']")
  end

  test "a missed grant change blocks enabling from an open list", ctx do
    rule = saved(ctx)
    {:ok, index, _} = live(ctx.conn, ctx.index)
    revoke(ctx.role, "members:view")
    index |> element("#enable-#{rule.id}") |> render_click()
    assert_redirect(index, ctx.index)
    assert {:ok, %{enabled: false, revision: 1}} = RuleEngine.fetch(ctx.scope, rule.id)
  end

  test "an incompatible installed binding leaves the unsaved preview draft intact", ctx do
    view = draft(ctx)

    Repo.insert!(%Binding{
      account_id: ctx.scope.account.id,
      plugin_id: "missing.provider",
      enabled: true,
      revision: 1,
      generation: Ecto.UUID.generate(),
      contract_id: "old",
      settings_version: 1
    })

    submit(view, "#preview-rule", %{
      "/sample/total/value" => "500",
      "/then/inputs/points/value" => "17"
    })

    assert has_element?(view, "#rule-summary", "points set to 17")
    assert has_element?(view, "[id='rule:sample:total:value'][value='500']")
    refute has_element?(view, "#rule-preview")
    assert {:ok, []} = RuleEngine.list(ctx.scope)
  end
end

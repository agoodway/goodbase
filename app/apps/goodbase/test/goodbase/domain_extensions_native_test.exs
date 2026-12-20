defmodule GoodBase.DomainExtensionsNativeTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AuthorizationFixtures

  alias GoodBase.{
    FeatureFlags,
    Hooks,
    Notifications,
    Plugins,
    Settings,
    Storage,
    Templates,
    TestEnv
  }

  alias GoodBase.Hooks.{Definition, Handler}

  @kinds ~w(notification_source settings_source email_template_source feature_flag_source storage_uploader hook_source hook_provider rule_provider)a
  @record %{
    id: "demo.domain",
    activation: :installation,
    app: :demo_domain,
    entry: __MODULE__,
    grants: [],
    allowed_kinds: @kinds
  }
  def manifest do
    %{
      "id" => @record.id,
      "version" => "1.0.0",
      "format" => 1,
      "host_api" => "~> 1.0",
      "requires" => [],
      "services" => [],
      "schema" => nil,
      "handlers" => []
    }
  end

  def handle(_, _, _, _), do: :ok

  def registrations do
    for kind <- @kinds do
      %{
        kind: kind,
        key: "demo",
        capability: nil,
        options: %{module: if(kind == :storage_uploader, do: __MODULE__.Upload, else: __MODULE__)}
      }
    end
  end

  defmodule Upload do
    use GoodBase.Storage.Uploader
    @impl true
    def key, do: "demo"
  end

  def key, do: "demo"
  def name, do: "Demo"
  def settings, do: []
  def flags, do: []
  def render(_, _), do: %{title: "Demo"}

  def kinds do
    kind = %Notifications.Kind{
      name: "demo:posted",
      label: "Posted",
      description: "Posted",
      defaults: %{in_app: :immediate, email: :off},
      permission: "members:view",
      email_template: "demo:posted"
    }

    List.duplicate(kind, Process.get(:copies, 1))
  end

  def templates do
    [
      %GoodBase.EmailTemplates.Template{
        key: "demo:posted",
        label: "Posted",
        description: "Posted",
        defaults: %{subject: "Posted", text_body: "Posted", html_body: nil},
        sample: %{}
      }
    ]
  end

  def hooks do
    [
      %Definition{
        key: "demo.cart.check",
        version: 1,
        scope: :account,
        kind: :check,
        input: %{},
        consumers: [:rule]
      },
      %Definition{
        key: "demo.cart.list",
        version: 1,
        scope: :installation,
        kind: :contribute,
        input: %{},
        output: %{"id" => :string}
      }
    ]
  end

  def handlers do
    send(self(), {:owner, Plugins.catalog().order})

    [
      %Handler{
        key: "demo.cart.list",
        id: "list",
        version: 1,
        kind: :contribute,
        callback: __MODULE__
      }
    ]
  end

  def call(_, _), do: {:ok, [%{"id" => "demo"}]}

  def choices do
    send(self(), :choices)

    [
      %{
        handler: %Handler{key: "demo.cart.check", id: "limit", version: 1, kind: :check},
        configure: ["members:view"],
        fields: %{},
        inputs: %{}
      }
    ]
  end

  setup do
    old = :persistent_term.get(Hooks)

    :ok =
      :application.load(
        {:application, :demo_domain, [vsn: ~c"1.0.0", modules: [__MODULE__, Upload]]}
      )

    on_exit(fn ->
      :persistent_term.put(Hooks, old)
      Application.unload(:demo_domain)
    end)

    TestEnv.put_env_on_exit(:goodbase, Plugins, Application.fetch_env!(:goodbase, Plugins))
    TestEnv.merge_keyword_env(:goodbase, Plugins, admitted: [@record])
    :ok
  end

  test "cold candidate, published runtime and exclusion use one owner" do
    :persistent_term.erase(Hooks)
    Plugins.with_candidate(Plugins.candidate(), fn -> assert_sources(1) end)
    assert_received {:owner, ["demo.domain"]}
    refute_received {:owner, _}
    assert_received :choices
    refute_received :choices
    assert :ok = Hooks.validate!()
    assert_received {:owner, ["demo.domain"]}
    refute_received {:owner, _}
    assert_received :choices
    refute_received :choices
    assert_sources(1)

    assert {:ok, [%{"id" => "demo"}]} =
             Hooks.contribute(Hooks.Context.installation!(nil), "demo.cart.list", %{})

    assert Map.has_key?(Hooks.RuleEngine.index(), {"demo.cart.check", "limit"})
    assert {:ok, _} = Templates.Catalog.fetch("demo:posted")
    assert {:ok, Upload} = Storage.Catalog.fetch("demo")
    assert Notifications.Catalog.source_for("demo:posted") == __MODULE__
    TestEnv.merge_keyword_env(:goodbase, Plugins, admitted: [])
    assert :ok = Hooks.validate!()
    assert_sources(0)
    assert :error = Hooks.fetch("demo.cart.list")
    refute Map.has_key?(Hooks.RuleEngine.index(), {"demo.cart.check", "limit"})
    assert :error = Templates.Catalog.fetch("demo:posted")
    assert :error = Storage.Catalog.fetch("demo")
    refute Notifications.Catalog.kind?("demo:posted")
  end

  test "preferences and queued mail recheck current access" do
    Hooks.validate!()

    %{user: user, account: account, role: role} =
      member_with_custom_role(permissions: ["members:view"])

    scope = account_scope_fixture(user, account)

    assert {:ok, prefs} =
             Notifications.update_preferences(scope, [
               %{kind: "demo:posted", channel: :email, delivery: :immediate}
             ])

    assert Enum.any?(prefs, &(&1.kind.name == "demo:posted" and &1.email.source == :override))
    assert {:ok, 1} = Notifications.notify(account.id, "demo:posted", [user.id])
    n = Repo.get_by!(Notifications.Notification, kind: "demo:posted", user_id: user.id)

    Repo.delete_all(
      from rp in GoodBase.Authorization.RolePermission, where: rp.role_id == ^role.id
    )

    assert %{"skipped" => 1} = Notifications.DeliverJob.run(%{"ids" => [n.id]})
    assert Repo.reload(n).email_skip_reason == :ineligible
  end

  test "storage and hook dispatch follow the published catalog" do
    Hooks.validate!()
    %{user: user, account: account} = member_with_template_role("owner")
    scope = account_scope_fixture(user, account)
    upload = %{filename: "note.txt", binary: "demo", content_type: "text/plain"}
    assert {:ok, _} = Storage.upload_file(scope, "demo", upload)

    doc = %{
      "format" => 1,
      "priority" => 20,
      "hook" => "demo.cart.check",
      "hook_version" => 1,
      "when" => %{"always" => true},
      "then" => %{
        "kind" => "deny",
        "key" => "limit",
        "version" => 1,
        "provider" => "host",
        "inputs" => %{}
      }
    }

    assert {:ok, rule} = Hooks.RuleEngine.create(scope, doc)
    assert {:ok, _} = Hooks.RuleEngine.set_enabled(scope, rule.id, 1, true)

    assert {:error, %{reason: "limit"}} =
             Hooks.check(Hooks.Context.account!(scope), "demo.cart.check", %{})

    TestEnv.merge_keyword_env(:goodbase, Plugins, admitted: [])
    Hooks.validate!()
    assert {:error, :unknown_uploader} = Storage.upload_file(scope, "demo", upload)
    assert {:error, _} = Hooks.check(Hooks.Context.account!(scope), "demo.cart.check", %{})
  end

  test "a host false slot suppresses an installed source" do
    TestEnv.put_env_on_exit(:goodbase, :extra_notification_sources, demo: false)
    Hooks.validate!()
    refute Notifications.Catalog.kind?("demo:posted")
  end

  test "an incomplete provider is refused" do
    row = %Plugins.Registration{
      plugin_id: @record.id,
      key: "bad",
      kind: :notification_source,
      capability: nil,
      options: %{module: Upload}
    }

    assert_raise ArgumentError, ~r/Notifications.Source/, fn ->
      GoodBase.DomainExtensions.validate!(row)
    end
  end

  test "duplicate event IDs fail candidate validation" do
    Process.put(:copies, 2)
    assert_raise ArgumentError, ~r/duplicate notification kind/, &Plugins.candidate/0
  end

  test "overlapping host source fails before publication" do
    TestEnv.put_env_on_exit(:goodbase, :extra_notification_sources, other: __MODULE__)
    assert_raise ArgumentError, ~r/overlaps/, &Plugins.candidate/0
  end

  defp assert_sources(n) do
    for catalog <- [
          FeatureFlags.Catalog,
          Notifications.Catalog,
          Settings.Catalog,
          Templates.Catalog
        ] do
      assert Enum.count(catalog.sources(), &(&1 == __MODULE__)) == n
    end

    assert Enum.count(Storage.Catalog.uploaders(), &(&1 == Upload)) == n
  end
end

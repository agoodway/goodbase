Code.require_file("../../fixtures/plugins/configuration.exs", __DIR__)
Code.require_file("../../fixtures/plugins/acme_native/lib/plugin.ex", __DIR__)

defmodule GoodBase.Plugins.ConfigurationTest do
  use ExUnit.Case, async: false
  import GoodBase.AuthorizationFixtures
  alias AcmeNative.Plugin
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{PluginConfigurationFixtures, Plugins, Repo, TestEnv}
  alias GoodBase.Plugins.{Activation, Catalog, Configuration, Installed, Reconciler}

  @id "acme.native"
  @fields %{
    "name" => %{"type" => "string", "min" => 2, "max" => 8},
    "count" => %{"type" => "integer", "min" => 1, "max" => 10, "default" => 3},
    "active" => %{"type" => "boolean", "default" => false}
  }

  def entries, do: Process.get(:entries, %{})
  def ready?(_, _), do: true

  setup do
    :ok = :application.load({:application, :acme_native, [vsn: ~c"1.0.0", modules: [Plugin]]})
    on_exit(fn -> Application.unload(:acme_native) end)

    TestEnv.put_env_on_exit(:goodbase, Plugins,
      registration_validators: [
        settings: Configuration,
        secret_slots: Configuration,
        services: Configuration,
        browser_router: __MODULE__
      ]
    )

    TestEnv.put_env_on_exit(:goodbase, Activation, catalog: __MODULE__)
  end

  def validate!(%{kind: :browser_router}), do: :ok

  defp build(rows, host \\ %{}) do
    Process.put(Plugin, rows)

    record = %{
      id: @id,
      app: :acme_native,
      entry: Plugin,
      grants: [],
      activation: :account,
      allowed_kinds: Map.keys(Plugin.examples())
    }

    Catalog.build!([Map.merge(record, host)], %GoodBase.Hooks.Catalog{})
  end

  defp install(fields, version, extra \\ []) do
    row = %{Plugin.examples().settings | options: %{version: version, fields: fields}}
    catalog = build([Plugin.examples().browser_router, row | extra])
    entries = Installed.build!(catalog)
    Process.put(:entries, entries)

    %{
      contract_id: entries[@id].contract_id,
      settings_version: version,
      capabilities: ["read"],
      settings: %{"name" => "shop"},
      secret_refs: %{}
    }
  end

  defp owner do
    Sandbox.mode(Repo, :auto)
    on_exit(fn -> Sandbox.mode(Repo, :manual) end)
    %{account: account, user: user} = member_with_template_role("owner")

    on_exit(fn ->
      Repo.delete!(account)
      Repo.delete!(user)
      Reconciler.repair()
    end)

    account_scope_fixture(user, account)
  end

  test "rejects malformed constraints and defaults at admission" do
    for spec <- [
          %{"type" => "string", "min" => -1},
          %{"type" => "boolean", "max" => 1},
          %{"type" => "integer", "min" => 2, "max" => 1},
          %{"type" => "boolean", "required" => "false"},
          %{"type" => "integer", "default" => 0, "min" => 1},
          %{"type" => "string", "default" => false}
        ] do
      assert_raise ArgumentError, ~r/settings.*value/, fn -> install(%{"value" => spec}, 1) end
    end
  end

  test "validates replacements, preserves retained values on upgrade and rejects stale edits" do
    s = owner()
    a = install(Map.delete(@fields, "active"), 1)

    for {settings, path, code} <- PluginConfigurationFixtures.invalid_settings() do
      assert {:error, %{path: ^path, code: ^code}} =
               Activation.enable(s, @id, %{a | settings: settings}, 0)
    end

    assert {:ok, %{settings: %{"count" => 3}}} = Activation.enable(s, @id, a, 0)
    b = install(@fields, 2)
    assert {:error, :incompatible} = Activation.configure(s, @id, a, 1)
    assert {:error, :stale} = Activation.configure(s, @id, b, 0)
    assert {:ok, %{settings: values}} = Activation.configure(s, @id, %{b | settings: %{}}, 1)
    assert values == %{"name" => "shop", "count" => 3, "active" => false}
  end

  def choices(account, @id, "token") do
    case Process.get(:choices) do
      nil -> {:ok, [{"Primary", account <> "-1"}, {"Rotated", account <> "-2"}]}
      result -> result
    end
  end

  def fetch(account, @id, "token", version, mode) do
    if version in [account <> "-1", account <> "-2"] do
      {:ok, if(mode == :verify, do: :verified, else: "private-" <> version)}
    else
      {:error, "private-value"}
    end
  end

  test "slots require local capabilities and cannot overlap public settings" do
    row = Plugin.examples().secret_slots

    assert_raise ArgumentError, ~r/secret_slots/, fn ->
      install(%{}, 1, [put_in(row.options.slots, %{"token" => ["missing"]})])
    end

    assert_raise ArgumentError, ~r/secret_slots/, fn ->
      install(%{"token" => %{"type" => "string"}}, 1, [row])
    end
  end

  test "credentials stay scoped through choice failures, rotation and diagnostics" do
    s = owner()
    id = s.account.id
    a = install(@fields, 1, [Plugin.examples().secret_slots])
    assert entries()[@id].grants == %{"read" => ["token"]}
    attrs = %{a | secret_refs: %{"token" => {:replace, id <> "-1"}}}
    assert is_nil(Configuration.choices(s, @id, "token"))
    assert {:error, :unavailable} = Activation.enable(s, @id, attrs, 0)
    TestEnv.put_env_on_exit(:goodbase, Activation, catalog: __MODULE__, secrets: __MODULE__)
    Process.put(:choices, {:error, "private-value"})
    assert is_nil(Configuration.choices(s, @id, "token"))
    Process.delete(:choices)
    assert [{"Primary", version}, {"Rotated", next}] = Configuration.choices(s, @id, "token")
    assert version == id <> "-1"

    assert {:error, :unavailable} =
             Activation.enable(
               s,
               @id,
               %{attrs | secret_refs: %{"token" => {:replace, "unavailable"}}},
               0
             )

    assert {:ok, first} = Activation.enable(s, @id, attrs, 0)

    assert {:ok, second} =
             Activation.configure(
               s,
               @id,
               %{attrs | secret_refs: %{"token" => {:replace, next}}},
               1
             )

    assert {:error, :stale_binding} =
             Activation.effect(Activation.reference(first), "read", nil, fn -> :ok end, & &1)

    assert %{secrets: %{"token" => value}} =
             Activation.effect(Activation.reference(second), "read", nil, fn -> :ok end, & &1)

    assert value == "private-" <> next
    assert {:ok, detail} = Plugins.Administration.get(s, @id)
    assert {:ok, inventory} = Plugins.Administration.list(s)

    assert Map.take(detail.installed, [:fields, :settings_version, :secret_slots]) ==
             PluginConfigurationFixtures.installed()

    assert detail.secret_slots == ["token"]

    for hidden <- [version, next, "private-"],
        do: refute(inspect({detail, inventory}, limit: :infinity) =~ hidden)
  end

  test "choices rejects unauthorized, impersonated, execution scopes, undeclared slots and malformed outputs" do
    s = owner()
    install(@fields, 1, [Plugin.examples().secret_slots])
    TestEnv.put_env_on_exit(:goodbase, Activation, catalog: __MODULE__, secrets: __MODULE__)

    assert [{"Primary", _}, {"Rotated", _}] = Configuration.choices(s, @id, "token")
    assert is_nil(Configuration.choices(s, @id, "undeclared"))

    member = member_with_template_role("member")

    on_exit(fn ->
      Repo.delete!(member.account)
      Repo.delete!(member.user)
    end)

    member_scope = account_scope_fixture(member.user, member.account)
    assert is_nil(Configuration.choices(member_scope, @id, "token"))

    impersonated = %{s | impersonator: %{kind: :account, impersonation_id: Ecto.UUID.generate()}}
    assert is_nil(Configuration.choices(impersonated, @id, "token"))

    execution = %{s | execution: %{run_id: Ecto.UUID.generate()}}
    assert is_nil(Configuration.choices(execution, @id, "token"))

    for malformed <- [
          {:ok, [{"", "v1"}]},
          {:ok, [{"Label", ""}]},
          {:ok, [:not_a_tuple]},
          :unexpected
        ] do
      Process.put(:choices, malformed)
      assert is_nil(Configuration.choices(s, @id, "token"))
    end

    Process.delete(:choices)
  end

  alias GoodBase.Hooks.{Context, Invocation}
  alias GoodBase.Plugins.HostServices

  def services, do: ["native.notify"]
  def call(_, _, "native.notify", _), do: :ok

  test "host grants, manifest, adapter and requests must agree" do
    row = Plugin.examples().services
    Process.put(:native_services, ["native.notify"])
    assert_raise ArgumentError, ~r/grants/, fn -> build([row], %{adapter: __MODULE__}) end
    host = %{adapter: __MODULE__, grants: ["native.notify"]}

    assert_raise ArgumentError, ~r/grants/, fn ->
      build([row], %{host | adapter: HostServices})
    end

    assert_raise ArgumentError, ~r/services/, fn ->
      build([put_in(row.options.ids, ["account.time_zone"])], host)
    end

    assert build([row], host).by_id[@id].adapter == __MODULE__
  end

  test "the host time zone service reads only the trusted action account" do
    s = owner()
    ids = ["account.time_zone"]
    Process.put(:native_services, ids)
    row = Plugin.examples().services
    row = put_in(row.options.ids, ids)
    adapter = build([row], %{adapter: HostServices, grants: ids}).by_id[@id].adapter
    inv = %Invocation{context: Context.account!(s), handler_id: "read", kind: :action}
    assert {:ok, zone} = adapter.call(inv, "read", "account.time_zone", %{})
    assert zone == s.account.time_zone

    assert {:error, :forbidden} =
             adapter.call(inv, "read", "account.time_zone", %{
               "account_id" => Ecto.UUID.generate()
             })

    assert {:error, :forbidden} = adapter.call(inv, "other", "account.time_zone", %{})
    assert {:error, :forbidden} = adapter.call(inv, "read", "native.notify", %{})
  end
end

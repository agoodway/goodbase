defmodule GoodBaseWeb.PluginProvidersTest do
  use GoodBase.DataCase, async: false
  alias GoodBase.Accounts.Scope
  alias GoodBase.{AccountsFixtures, Hooks, Plugins, TestEnv}
  alias GoodBase.Plugins.{Cache, Host}
  alias GoodBaseWeb.CommandPalette

  def manifest do
    %{
      "id" => "demo.palette",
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
    [
      %{kind: :hook_provider, key: "palette", capability: nil, options: %{module: __MODULE__}},
      %{
        kind: :command_palette_provider,
        key: "search",
        capability: nil,
        options: %{hook: Process.get(:slot, "search.palette")}
      }
    ]
  end

  def handlers, do: [CommandPalette.named_provider_handler(__MODULE__, "search.palette")]
  def search(_, _), do: []

  setup do
    old = Hooks.runtime()

    :ok =
      :application.load({:application, :demo_palette, [vsn: ~c"1.0.0", modules: [__MODULE__]]})

    on_exit(fn ->
      :persistent_term.put(Hooks, old)
      Application.unload(:demo_palette)
    end)

    record = %{
      id: "demo.palette",
      activation: :installation,
      app: :demo_palette,
      entry: __MODULE__,
      grants: [],
      allowed_kinds: [:hook_provider, :command_palette_provider]
    }

    TestEnv.put_env_on_exit(
      :goodbase,
      Plugins,
      Keyword.put(Application.fetch_env!(:goodbase, Plugins), :admitted, [record])
    )

    TestEnv.put_env_on_exit(:goodbase, :extra_hook_providers, [])
    TestEnv.put_env_on_exit(:goodbase_web, :extra_command_palette_providers, [])
    TestEnv.put_env_on_exit(:goodbase_web, :command_palette, builtin: false)
    :ok
  end

  test "named slot resolves once, honors host overrides and disappears on disable or removal" do
    Hooks.validate!()
    assert {:ok, %{"demo.palette" => :active}} = Host.sync()
    on_exit(fn -> Cache.evict_installation("demo.palette") end)

    assert CommandPalette.providers() == [__MODULE__]
    Application.put_env(:goodbase_web, :extra_command_palette_providers, search: false)
    assert CommandPalette.providers() == []

    Application.put_env(:goodbase_web, :extra_command_palette_providers,
      search: CommandPalette.Builtin
    )

    assert CommandPalette.providers() == [CommandPalette.Builtin]
    Application.put_env(:goodbase_web, :extra_command_palette_providers, [])
    assert CommandPalette.providers() == [__MODULE__]

    admin = Scope.for_user(AccountsFixtures.superadmin_fixture())
    inst = Host.installation("demo.palette")
    assert {:ok, _} = Host.disable(admin, "demo.palette", inst.revision)
    assert CommandPalette.providers() == []

    TestEnv.merge_keyword_env(:goodbase, Plugins, admitted: [])
    Hooks.validate!()
    assert CommandPalette.providers() == []
  end

  test "unresolved slot cannot be published" do
    Process.put(:slot, "other.palette")
    assert_raise ArgumentError, ~r/unknown command palette slot/, &Plugins.candidate/0
  end
end

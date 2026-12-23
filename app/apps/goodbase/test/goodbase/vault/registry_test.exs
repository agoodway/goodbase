Code.require_file("../../fixtures/plugins/acme_native/lib/plugin.ex", __DIR__)

defmodule GoodBase.Vault.RegistryTest do
  use GoodBase.VaultCase, async: false

  alias AcmeNative.Plugin
  alias GoodBase.Plugins.{Catalog, Registration}
  alias GoodBase.TestEnv
  alias GoodBase.Vault.Registry

  defmodule Other do
    @behaviour GoodBase.Vault.Source
    @impl true
    def namespaces, do: Application.get_env(:goodbase, __MODULE__, [])
  end

  defmodule Raising do
    @behaviour GoodBase.Vault.Source
    @impl true
    def namespaces, do: raise("boom")
  end

  def enabled?, do: true

  @record %{
    activation: :installation,
    id: "acme.native",
    app: :acme_native,
    entry: Plugin,
    grants: [],
    allowed_kinds: [:vault_namespace]
  }

  setup do
    :ok =
      :application.load(
        {:application, :acme_native, [vsn: ~c"1.0.0", modules: [Plugin, AcmeNative.Second]]}
      )

    on_exit(fn -> Application.unload(:acme_native) end)
    TestEnv.put_env_on_exit(:goodbase, :extra_vault_sources, [])
    put_vault_config(sources: [])
    Process.put(GoodBase.Plugins, build([]))
    :ok
  end

  defp build(records), do: Catalog.build!(records, %GoodBase.Hooks.Catalog{})

  defp row(overrides \\ %{}) do
    Map.merge(
      %{
        kind: :vault_namespace,
        key: "native",
        capability: nil,
        owns: false,
        revision: 1,
        options: %{module: Plugin}
      },
      overrides
    )
  end

  defp plugin!(rows) do
    Process.put(Plugin, rows)
    Process.put(GoodBase.Plugins, build([@record]))
  end

  defp other(specs) do
    TestEnv.put_env_on_exit(:goodbase, Other, specs)
    config = Application.get_env(:goodbase, GoodBase.Vault, [])
    put_vault_config(sources: Enum.uniq(Keyword.get(config, :sources, []) ++ [Other]))
  end

  defp problems do
    assert {:error, problems} = Registry.namespaces()
    problems
  end

  test "collects every source with its owner, sorted by ID" do
    declare([
      [
        id: "myapp.tokens",
        required: {__MODULE__, :enabled?},
        key: :dedicated,
        key_source: {GoodBase.VaultCase.FakeKMS, region: "x"},
        reencrypt: [{MyApp.Token, [:secret]}],
        check_only: false
      ],
      [id: "myapp.reports", reencrypt: MyApp.Reencryptor]
    ])

    TestEnv.put_env_on_exit(:goodbase, :extra_vault_sources, billing: Other, dropped: false)
    TestEnv.put_env_on_exit(:goodbase, Other, [[id: "billing.cards", required: :always]])
    plugin!([row()])

    assert {:ok, namespaces} = Registry.namespaces()

    assert Enum.map(namespaces, &{&1.id, &1.owner}) == [
             {"acme.native.tokens", {:plugin, "acme.native"}},
             {"billing.cards", {:app, "billing"}},
             {"myapp.reports", {:user, "myapp"}},
             {"myapp.tokens", {:user, "myapp"}}
           ]

    tokens = List.last(namespaces)
    assert tokens.required == {__MODULE__, :enabled?}
    assert tokens.key == :dedicated
    assert tokens.reencrypt == [{MyApp.Token, [:secret]}]
    assert hd(namespaces).required == :never
  end

  test "a false or nil extra source is dropped" do
    TestEnv.put_env_on_exit(:goodbase, :extra_vault_sources, billing: false, other: nil)
    assert {:ok, []} = Registry.namespaces()
  end

  test "rejects a namespace ID declared by two sources" do
    declare([[id: "myapp.tokens"]])
    other([[id: "myapp.tokens"]])
    assert [problem] = problems()
    assert problem =~ ~s("myapp.tokens" is declared more than once)
    assert problem =~ "GoodBase.VaultCase.Source"
    assert problem =~ "Other"
  end

  test "rejects IDs whose dedicated key variables collide" do
    declare([[id: "a-b.x"], [id: "a_b.x"]])
    assert [problem] = problems()
    assert problem =~ "GOODBASE_VAULT_KEY_A_B__X"
    assert problem =~ ~s("a-b.x" and "a_b.x")
  end

  test "rejects an ID whose key variable is another namespace's previous-key variable" do
    declare([[id: "a.b"], [id: "a.b_previous"]])
    assert [problem] = problems()
    assert problem =~ "GOODBASE_VAULT_KEY_A__B_PREVIOUS"
    assert problem =~ ~s("a.b" and "a.b_previous")
  end

  test "an optional app declares only under its own prefix" do
    TestEnv.put_env_on_exit(:goodbase, :extra_vault_sources, billing: Other)
    TestEnv.put_env_on_exit(:goodbase, Other, [[id: "other.x"], [id: "billingx.y"]])
    assert [a, b] = problems()
    assert a =~ ~s(namespace "other.x" must start with "billing.")
    assert b =~ ~s(namespace "billingx.y" must start with "billing.")
  end

  test "a plugin declares only under its plugin ID" do
    Process.put(:native_vault_namespaces, [[id: "acme.other"]])
    plugin!([row()])
    assert [problem] = problems()
    assert problem =~ ~s(namespace "acme.other" must start with "acme.native.")
  end

  test "a user source cannot claim a reserved first segment" do
    TestEnv.put_env_on_exit(:goodbase, :extra_vault_sources, billing: Other)
    TestEnv.put_env_on_exit(:goodbase, Other, [])
    plugin!([row()])

    declare(for segment <- ~w(core webhooks cdc goodbase billing acme), do: [id: segment <> ".x"])

    assert [_, _, _, _, _, _] = problems = problems()
    assert Enum.all?(problems, &(&1 =~ "reserved first segment"))
  end

  test "rejects unknown keys and invalid values" do
    declare([
      [id: "myapp.a", secret: "x"],
      [id: "myapp.b", required: {__MODULE__, :missing}],
      [id: "myapp.c", required: {Nope.Missing, :enabled?}],
      [id: "myapp.d", key: :other],
      [id: "myapp.e", legacy_env: {"X", ""}],
      [id: "myapp.f", reencrypt: [{MyApp.Token, []}]],
      [id: "myapp.g", check_only: "yes"],
      [id: "myapp.h", key_source: {MyApp.Kms, :bad}],
      [id: "myapp.i", id: "myapp.i"],
      [id: "Bad.ID"],
      [key: :derived]
    ])

    problems = problems()
    assert length(problems) == 11
    assert Enum.any?(problems, &(&1 =~ ~s("myapp.a" has unknown key :secret)))
    assert Enum.any?(problems, &(&1 =~ ~s("myapp.b" has an invalid :required)))
    assert Enum.any?(problems, &(&1 =~ ~s("myapp.c" has an invalid :required)))
    assert Enum.any?(problems, &(&1 =~ ~s("myapp.i" repeats key :id)))
    assert Enum.count(problems, &(&1 =~ "no valid :id")) == 2
  end

  test "reports every problem together, and a raising source is a problem" do
    declare([[id: "webhooks.x"], [id: "myapp.x", nope: 1], [id: "myapp.y"]])
    other([[id: "myapp.y"]])
    TestEnv.put_env_on_exit(:goodbase, :extra_vault_sources, billing: Raising)
    put_vault_config(sources: [GoodBase.VaultCase.Source, Other, String])

    problems = problems()
    assert length(problems) == 5
    assert Enum.any?(problems, &(&1 =~ "Raising: namespaces/0 raised RuntimeError"))
    assert Enum.any?(problems, &(&1 =~ "String: is not a vault source"))
    assert Enum.any?(problems, &(&1 =~ ~s("webhooks.x" uses the reserved)))
    assert Enum.any?(problems, &(&1 =~ ~s("myapp.x" has unknown key :nope)))
    assert Enum.any?(problems, &(&1 =~ ~s("myapp.y" is declared more than once)))
  end

  test "plugin registrations need a namespaces/0 module and nothing else" do
    plugin!([row()])

    assert [%{options: %{module: Plugin}} = r] =
             Registration.list(build([@record]), :vault_namespace)

    assert Registry.validate!(r) == :ok
    assert Registration.public(r)["options"] == %{}

    for bad <- [
          row(%{options: %{module: Plugin, extra: true}}),
          row(%{options: %{}}),
          row(%{capability: "read"}),
          row(%{owns: true}),
          row(%{options: %{module: AcmeNative.Second}}),
          row(%{options: %{module: String}})
        ] do
      Process.put(Plugin, [bad])
      assert_raise ArgumentError, fn -> build([@record]) end
    end
  end
end

defmodule GoodBase.RegistriesParityTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  alias GoodBase.Accounts.Scope
  alias GoodBase.{Caches, Views}

  defmodule Orders do
    use GoodBase.Views.Page
    def key, do: "app:orders2"
    def permission, do: nil
    def filters, do: []
    def columns, do: ["number"]
    def default_columns, do: columns()
    def sorts, do: ["owner2.name.asc"]
  end

  def info, do: %{running?: true, entry_count: 1, memory_bytes: 30}
  def keys(_limit), do: [:item]
  def fetch(:item), do: {:ok, "private"}

  defp configure(key, value), do: GoodBase.TestEnv.put_env_on_exit(:goodbase, key, value)

  test "members may save personal views up to a configured limit" do
    configure(:extra_view_pages, app: Orders, removed: false)
    configure(Views, personal_limit: 1)
    assert :ok = Views.Catalog.validate!()
    account = account_fixture()
    user = user_fixture()
    account_user_fixture(user, account, :member)
    scope = account_scope_fixture(user, account)

    attrs = %{
      "name" => "Mine",
      "columns" => ["number"],
      "sort" => "owner2.name.asc",
      "filters" => %{}
    }

    assert {:ok, _} = Views.create_view(scope, Orders.key(), attrs)

    assert {:error, %Ecto.Changeset{}} =
             Views.create_view(scope, Orders.key(), %{attrs | "name" => "More"})

    assert {:error, :unauthorized} =
             Views.list_views(%{scope | user: user_fixture()}, Orders.key())
  end

  test "extra namespaces and adapter caches preserve permission and redaction checks" do
    configure(:extra_app_namespaces,
      app: [[id: "orders", label: "Orders", match: :order]],
      removed: false
    )

    configure(Caches,
      caches: [
        [
          id: "custom",
          name: "Custom",
          kind: :custom,
          module: __MODULE__,
          clearable?: false,
          redact_keys: ["item"]
        ]
      ]
    )

    assert :ok = Caches.Catalog.validate!()
    assert Enum.any?(hd(Caches.Catalog.list()).namespaces, &(&1.id == "orders"))
    assert {:error, :unauthorized} = Caches.inspect_cache(user_scope_fixture(), "custom")
    admin = Scope.for_user(superadmin_fixture())
    assert {:ok, %{entry_count: 1}} = Caches.inspect_cache(admin, "custom")
    assert {:ok, %{entries: [%{key: :item}]}} = Caches.list_entries(admin, "custom")
    assert {:ok, %{redacted?: true}} = Caches.inspect_entry(admin, "custom", :item)
  end
end

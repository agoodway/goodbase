defmodule GoodBase.Notifications.CatalogTest do
  use ExUnit.Case, async: false

  alias GoodBase.Notifications.{Catalog, Kind}
  alias GoodBase.Notifications.Sources.Members
  alias GoodBase.NotificationsFixtures.FixtureSource

  defmodule DupA do
    @behaviour GoodBase.Notifications.Source
    def key, do: "x"
    def name, do: "X"
    def render(_n, _s), do: %{title: "", body: nil, path: nil}

    def kinds,
      do: [
        %Kind{
          name: "x:a",
          label: "A",
          description: "A",
          defaults: %{in_app: :immediate, email: :off}
        }
      ]
  end

  defmodule DupB do
    @behaviour GoodBase.Notifications.Source
    def key, do: "x"
    def name, do: "X again"
    def render(_n, _s), do: %{title: "", body: nil, path: nil}

    def kinds,
      do: [
        %Kind{
          name: "x:a",
          label: "A",
          description: "A",
          defaults: %{in_app: :immediate, email: :off}
        }
      ]
  end

  defmodule BadPrefix do
    @behaviour GoodBase.Notifications.Source
    def key, do: "billing"
    def name, do: "Billing"
    def render(_n, _s), do: %{title: "", body: nil, path: nil}

    def kinds,
      do: [
        %Kind{
          name: "invoices:due",
          label: "Due",
          description: "Due",
          defaults: %{in_app: :immediate, email: :off}
        }
      ]
  end

  defmodule BadPermission do
    @behaviour GoodBase.Notifications.Source
    def key, do: "billing"
    def name, do: "Billing"
    def render(_n, _s), do: %{title: "", body: nil, path: nil}

    def kinds,
      do: [
        %Kind{
          name: "billing:due",
          label: "Due",
          description: "Due",
          permission: "billing:nope",
          defaults: %{in_app: :immediate, email: :off}
        }
      ]
  end

  defmodule BadDefault do
    @behaviour GoodBase.Notifications.Source
    def key, do: "billing"
    def name, do: "Billing"
    def render(_n, _s), do: %{title: "", body: nil, path: nil}

    def kinds,
      do: [
        %Kind{
          name: "billing:due",
          label: "Due",
          description: "Due",
          defaults: %{in_app: :digest, email: :off}
        }
      ]
  end

  defp with_sources(sources) do
    original = Application.get_env(:goodbase, GoodBase.Notifications)
    on_exit(fn -> Application.put_env(:goodbase, GoodBase.Notifications, original) end)

    Application.put_env(
      :goodbase,
      GoodBase.Notifications,
      Keyword.put(original, :sources, sources)
    )
  end

  test "grouped/0 lists upstream sources, then configured ones" do
    GoodBase.TestEnv.put_env_on_exit(:goodbase, :extra_notification_sources, [])
    assert [{Members, members}, {FixtureSource, _}] = Catalog.grouped()

    assert Enum.map(members, & &1.name) ==
             ["members:added", "members:roles_changed", "members:joined"]
  end

  test "fetch!/1 raises for a kind outside the catalog" do
    assert Catalog.fetch!("fixture:ping").defaults == %{in_app: :immediate, email: :immediate}

    assert_raise ArgumentError, ~s(unknown notification kind "fixture:pong"), fn ->
      Catalog.fetch!("fixture:pong")
    end
  end

  test "source_for/1 names the declaring source" do
    assert Catalog.source_for("members:joined") == Members
    assert Catalog.source_for("fixture:ping") == FixtureSource
    assert Catalog.source_for("gone:kind") == nil
  end

  test "extra_notification_sources merges independently of user sources and skips false/nil" do
    original_extra = Application.get_env(:goodbase, :extra_notification_sources)

    on_exit(fn ->
      if is_nil(original_extra),
        do: Application.delete_env(:goodbase, :extra_notification_sources),
        else: Application.put_env(:goodbase, :extra_notification_sources, original_extra)
    end)

    Application.put_env(:goodbase, :extra_notification_sources,
      ext: DupA,
      disabled: false,
      unset: nil
    )

    with_sources([FixtureSource])

    assert Catalog.sources() == [Members, DupA, FixtureSource]
    assert Catalog.validate!() == :ok

    Application.put_env(:goodbase, :extra_notification_sources, bad: Members)

    assert_raise ArgumentError, ~r/always present/, &Catalog.validate!/0
  end

  describe "validate!/0" do
    test "accepts the configured catalog", do: assert(Catalog.validate!() == :ok)

    test "rejects a duplicate name" do
      with_sources([DupA, DupB])
      assert_raise ArgumentError, ~r/duplicate/, &Catalog.validate!/0
    end

    test "rejects a name without the source's prefix" do
      with_sources([BadPrefix])
      assert_raise ArgumentError, ~r/must be "billing:/, &Catalog.validate!/0
    end

    test "rejects a module that is not a source" do
      with_sources([String])
      assert_raise ArgumentError, ~r/not a GoodBase.Notifications.Source/, &Catalog.validate!/0
    end

    test "rejects an upstream source listed in config" do
      with_sources([Members])
      assert_raise ArgumentError, ~r/always present/, &Catalog.validate!/0
    end

    test "rejects a permission outside the permission catalog" do
      with_sources([BadPermission])
      assert_raise ArgumentError, ~r/unknown permission "billing:nope"/, &Catalog.validate!/0
    end

    test "rejects a default the channel does not allow" do
      with_sources([BadDefault])
      assert_raise ArgumentError, ~r/invalid defaults/, &Catalog.validate!/0
    end
  end
end

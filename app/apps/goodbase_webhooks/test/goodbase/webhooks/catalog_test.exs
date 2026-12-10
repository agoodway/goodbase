defmodule GoodBase.Webhooks.CatalogTest do
  use ExUnit.Case, async: false

  alias GoodBase.Webhooks.{Catalog, EventType}

  defmodule Good do
    @moduledoc false
    def key, do: "orders"
    def name, do: "Orders"

    def types,
      do: [%EventType{name: "orders:paid", label: "Paid", description: "d", sample: %{"a" => 1}}]
  end

  defmodule Duplicate do
    @moduledoc false
    def key, do: "orders"
    def name, do: "Orders again"

    def types,
      do: [%EventType{name: "orders:paid", label: "Paid", description: "d", sample: %{}}]
  end

  defmodule WrongPrefix do
    @moduledoc false
    def key, do: "orders"
    def name, do: "Orders"

    def types,
      do: [%EventType{name: "invoices:paid", label: "Paid", description: "d", sample: %{}}]
  end

  defmodule BadFormat do
    @moduledoc false
    def key, do: "orders"
    def name, do: "Orders"

    def types,
      do: [%EventType{name: "orders:Paid-Now", label: "Paid", description: "d", sample: %{}}]
  end

  defmodule AtomKeys do
    @moduledoc false
    def key, do: "orders"
    def name, do: "Orders"

    def types,
      do: [
        %EventType{
          name: "orders:paid",
          label: "Paid",
          description: "d",
          sample: %{"nested" => %{id: 1}}
        }
      ]
  end

  defmodule NotJson do
    @moduledoc false
    def key, do: "orders"
    def name, do: "Orders"

    def types,
      do: [
        %EventType{
          name: "orders:paid",
          label: "Paid",
          description: "d",
          sample: %{"pid" => self()}
        }
      ]
  end

  defmodule NotASource do
    @moduledoc false
  end

  setup do
    original = Application.get_env(:goodbase_webhooks, GoodBase.Webhooks)
    on_exit(fn -> Application.put_env(:goodbase_webhooks, GoodBase.Webhooks, original) end)
    :ok
  end

  defp put_sources(sources) do
    config = Application.get_env(:goodbase_webhooks, GoodBase.Webhooks, [])

    Application.put_env(
      :goodbase_webhooks,
      GoodBase.Webhooks,
      Keyword.put(config, :sources, sources)
    )
  end

  test "matches?/2 matches exact names and whole sources only" do
    assert Catalog.matches?(["orders:*"], "orders:paid")
    refute Catalog.matches?(["orders:*"], "order:paid")
    refute Catalog.matches?(["orders:*"], "ordersx:paid")
    assert Catalog.matches?(["example:ping"], "example:ping")
    refute Catalog.matches?(["example:ping"], "example:pingx")
    refute Catalog.matches?(["example:ping"], "example:order_paid")
    refute Catalog.matches?([], "example:ping")
  end

  test "the example source is listed in test, and the catalog is valid" do
    assert Catalog.type?("example:ping")
    assert Catalog.type?("example:order_paid")
    refute Catalog.type?("example:nope")
    assert {:ok, %EventType{sample: %{"message" => _}}} = Catalog.fetch("example:ping")
    assert Catalog.validate!() == :ok
  end

  test "fetch!/1 raises for a name outside the catalog" do
    assert_raise ArgumentError, ~r/unknown webhook event type/, fn ->
      Catalog.fetch!("example:nope")
    end
  end

  test "validate!/0 accepts a well-formed second source" do
    put_sources([GoodBase.Webhooks.Example, Good])
    assert Catalog.validate!() == :ok
    assert Catalog.type?("orders:paid")
  end

  test "validate!/0 raises on each kind of bad source" do
    for {sources, message} <- [
          {[Good, Duplicate], ~r/duplicate webhook event type "orders:paid"/},
          {[WrongPrefix], ~r/must be "orders:<name>"/},
          {[BadFormat], ~r/must be "orders:<name>"/},
          {[AtomKeys], ~r/string-keyed/},
          {[NotJson], ~r/string-keyed/},
          {[NotASource], ~r/is not a GoodBase.Webhooks.Source/}
        ] do
      put_sources(sources)
      assert_raise ArgumentError, message, &Catalog.validate!/0
    end
  end
end

defmodule GoodBase.Views.CatalogTest do
  use ExUnit.Case, async: false

  alias GoodBase.Views.Catalog
  alias GoodBase.Views.Pages.Members
  alias GoodBase.ViewsFixtures.FixturePage

  defmodule Orders do
    @moduledoc "A page type whose callbacks return the test process's `:orders_page` overrides."
    use GoodBase.Views.Page

    defp get(key, default), do: Keyword.get(Process.get(:orders_page, []), key, default)

    def key, do: get(:key, "orders")
    def permission, do: get(:permission, "fixture:view")
    def filters, do: [{"status", {:pattern, ~r/\Aeq\.open\z/}}]
    def columns, do: ~w(number total)
    def default_columns, do: get(:default_columns, ~w(number))
    def sorts, do: get(:sorts, ~w(number.asc))
  end

  defmodule BadBuiltIn do
    use GoodBase.Views.Page
    def key, do: "bad_built_in"
    def permission, do: "fixture:view"
    def filters, do: []
    def columns, do: ~w(number)
    def default_columns, do: ~w(number)
    def sorts, do: ~w(number.asc)

    def built_in_views,
      do: [
        %{
          key: "open",
          label: "Open",
          filters: %{"status" => "eq.open"},
          columns: ~w(number),
          sort: "number.asc"
        }
      ]
  end

  defp with_pages(pages) do
    original = Application.get_env(:goodbase, GoodBase.Views)
    on_exit(fn -> Application.put_env(:goodbase, GoodBase.Views, original) end)
    Application.put_env(:goodbase, GoodBase.Views, pages: pages)
  end

  test "lists the upstream page types first, then the configured ones" do
    assert Catalog.pages() == [Members, FixturePage]
    assert Catalog.validate!() == :ok

    with_pages([Orders])
    assert Catalog.pages() == [Members, Orders]
    assert Catalog.fetch("orders") == {:ok, Orders}
    assert Catalog.fetch("members") == {:ok, Members}
    assert Catalog.fetch("fixture") == :error
    assert Catalog.fetch(:orders) == :error
  end

  test "a page type gets the default built-in view" do
    assert Orders.built_in_views() == [
             %{key: "all", label: "All", filters: %{}, columns: ["number"], sort: "number.asc"}
           ]

    assert Orders.required_columns() == []
    assert Orders.validate_refs(nil, %{}) == :ok
  end

  test "validate!/0 refuses a bad configuration" do
    for {pages, message} <- [
          {[Members], ~r/always present/},
          {[String], ~r/is not a GoodBase.Views.Page/},
          {[BadBuiltIn], ~r/invalid built-in view "open"/}
        ] do
      with_pages(pages)
      assert_raise ArgumentError, message, fn -> Catalog.validate!() end
    end
  end

  test "validate!/0 refuses a bad page type" do
    with_pages([FixturePage, Orders])

    for {overrides, message} <- [
          {[key: "fixture"], ~r/duplicate view page key "fixture"/},
          {[key: "Bad Key"], ~r/key "Bad Key"/},
          {[permission: "orders:veiw"], ~r/unknown permission "orders:veiw"/},
          {[default_columns: ~w(number missing)], ~r/default_columns outside columns/},
          {[default_columns: []], ~r/no default columns/},
          {[sorts: []], ~r/sorts/},
          {[sorts: ["number"]], ~r/sorts/}
        ] do
      Process.put(:orders_page, overrides)
      assert_raise ArgumentError, message, fn -> Catalog.validate!() end
    end
  end
end

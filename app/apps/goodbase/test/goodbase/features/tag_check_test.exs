defmodule GoodBase.Features.TagCheckTest do
  use ExUnit.Case, async: true

  alias GoodBase.Features.{Catalog, TagCheck}

  defmodule Orders do
    @moduledoc false
    def feature do
      %{
        id: "orders",
        units: [
          %{
            id: "orders.checkout",
            name: "Place an order",
            operations: ["orders.checkout"],
            outcomes: %{success: "the order belongs to the account", rejected: "no order"}
          }
        ]
      }
    end
  end

  defp problems(dir, source) do
    file = Path.join(dir, "orders_test.exs")
    File.write!(file, source)
    catalog = Catalog.build(sources: [{"test", Orders}], strict: true)
    TagCheck.problems(catalog, [file], dir)
  end

  @tag :tmp_dir
  test "accepts tags the catalog declares, merged as ExUnit merges them", %{tmp_dir: dir} do
    assert problems(dir, """
           defmodule OrdersTest do
             use ExUnit.Case
             @moduletag unit: "orders.checkout"
             @tag outcome: :success
             test "a", ctx, do: ctx
             describe "refused" do
               @describetag outcome: :rejected
               test "b", ctx, do: ctx
             end
             @tag :slow
             test "proves no outcome", ctx, do: ctx
           end
           """) == []
  end

  @tag :tmp_dir
  test "names the file, line and fix for each mistake", %{tmp_dir: dir} do
    assert problems(dir, """
           defmodule OrdersTest do
             use ExUnit.Case
             @tag unit: "orders.chekout", outcome: :success
             test "typo", ctx, do: ctx
             @tag unit: "orders.checkout", outcome: :invalid
             test "undeclared", ctx, do: ctx
             @tag unit: "orders.checkout"
             test "no outcome", ctx, do: ctx
             describe "d" do
               @describetag outcome: :success
               test "no unit", ctx, do: ctx
             end
             @tag unit: @unit, outcome: :success
             test "not literal", ctx, do: ctx
           end
           """) == [
             ~s(orders_test.exs:4: test "typo" is tagged unit: "orders.chekout", which no feature source declares. Units: orders.checkout. Fix the tag, or declare the unit in a GoodBase.Features.Source registered under config :goodbase, :extra_feature_sources),
             ~s(orders_test.exs:6: test "undeclared" is tagged outcome: :invalid, which orders.checkout doesn't declare. Tag one of :success, :rejected, or declare it in GoodBase.Features.TagCheckTest.Orders \(test\)),
             ~s(orders_test.exs:8: test "no outcome" is tagged unit: "orders.checkout" with no outcome. Tag the outcome it proves, such as @tag outcome: :success),
             ~s(orders_test.exs:11: test "no unit" is tagged outcome: :success with no unit. Tag the unit too, such as @tag unit: "orders.checkout"),
             ~s(orders_test.exs:13: the unit tag is @unit. Write it as a literal, such as unit: "orders.checkout", so the catalog check can read it)
           ]
  end

  @tag :tmp_dir
  test "tags on one test don't carry over to the next", %{tmp_dir: dir} do
    assert [only] =
             problems(dir, """
             defmodule OrdersTest do
               use ExUnit.Case
               @tag unit: "orders.checkout", outcome: :success
               test "tagged", ctx, do: ctx
               @tag outcome: :rejected
               test "outcome only", ctx, do: ctx
             end
             """)

    assert only =~
             ~s(orders_test.exs:6: test "outcome only" is tagged outcome: :rejected with no unit)
  end
end

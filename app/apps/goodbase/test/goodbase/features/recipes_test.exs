defmodule GoodBase.Features.RecipesTest do
  use ExUnit.Case, async: true

  alias GoodBase.Features.{Catalog, Recipes}

  @moduletag :tmp_dir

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

  @front """
  ---
  title: "Orders"
  paths:
    - "app/apps/shop/lib/**"
  ---
  """

  defp catalog, do: Catalog.build(sources: [{"test", Orders}], strict: true)

  # Writes files under a repository root, then reads them as upstream's
  # recipes or as the app's.
  defp recipes(root, files) do
    File.mkdir_p!(Path.join(root, "app/apps/shop/lib"))
    File.write!(Path.join(root, "app/apps/shop/lib/orders.ex"), "")

    for {where, name, body} <- files do
      {dir, app} =
        case where do
          :upstream -> {".claude/skills/verify-goodbase/features", nil}
          app -> {"app/apps/#{app}/verify", app}
        end

      file = Path.join([root, dir, name])
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, body)
      Recipes.read(root, file, app)
    end
  end

  defp messages(root, files),
    do: catalog() |> Recipes.problems(recipes(root, files), root) |> Enum.map(& &1.message)

  test "a product recipe passes when its ID starts with the app's name", %{tmp_dir: root} do
    assert messages(root, [
             {:upstream, "account-users.md", @front <> "# Users\n"},
             {:shop, "shop-members.md", @front <> "- **Order.** (orders.checkout: success)\n"}
           ]) == []
  end

  test "a product recipe fails without the prefix or with upstream's name, and the error names a fix",
       %{tmp_dir: root} do
    assert [missing, upstream, taken] =
             messages(root, [
               {:upstream, "account-users.md", @front},
               {:upstream, "account-roles.md", @front},
               {:shop, "members.md", @front},
               {:shop, "account-users.md", @front},
               {:account, "account-roles.md", @front}
             ])

    assert missing =~ "recipe ID members must start with shop-"
    assert missing =~ "Rename the file to shop-members.md"
    refute missing =~ "upstream's"

    assert upstream =~
             "account-users is upstream's .claude/skills/verify-goodbase/features/account-users.md"

    assert upstream =~ "Rename the file to shop-account-users.md"
    assert taken =~ "recipe ID account-roles is upstream's"
    assert taken =~ "name this one account-roles-account.md"
  end

  test "the prefix uses hyphens for an app name with underscores", %{tmp_dir: root} do
    assert messages(root, [{:widget_shop, "widget-shop-orders.md", @front}]) == []
    assert [message] = messages(root, [{:widget_shop, "widget_shop_orders.md", @front}])
    assert message =~ "must start with widget-shop-"
  end

  test "a label must name a declared unit and outcome, outside code", %{tmp_dir: root} do
    body =
      @front <>
        """
        - **Order.** Click Buy. (orders.checkout: success)
        - **Refused.** (orders.checkout: rejected) (orders.chekout: success)
        - **Odd.** (orders.checkout: invalid)

        ```
        (orders.nothing: success)
        ```
        """

    assert [unknown, undeclared] = messages(root, [{:upstream, "orders.md", body}])
    assert unknown =~ "line 7: (orders.chekout: success) names a unit no feature source declares"
    assert unknown =~ "units: orders.checkout"

    assert undeclared =~
             "line 8: (orders.checkout: invalid) names an outcome orders.checkout doesn't declare"

    assert undeclared =~ "Label one of success, rejected"

    assert Recipes.steps(recipes(root, [{:upstream, "orders.md", body}])) == %{
             {"orders.checkout", "success"} => ["orders"],
             {"orders.checkout", "rejected"} => ["orders"],
             {"orders.chekout", "success"} => ["orders"],
             {"orders.checkout", "invalid"} => ["orders"]
           }
  end

  test "every recipe needs paths that match code", %{tmp_dir: root} do
    stale = String.replace(@front, "shop/lib/**", "shop/lib/gone/**")

    assert [none, gone, bad] =
             messages(root, [
               {:upstream, "a.md", "# A\n"},
               {:upstream, "b.md", stale},
               {:upstream, "c.md", "---\npaths: app/**\n---\n"}
             ])

    assert none =~ "front matter needs paths"
    assert gone =~ ~s(paths glob "app/apps/shop/lib/gone/**" matches no file)
    assert bad =~ "is not id, title or a paths list"
  end
end

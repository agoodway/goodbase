defmodule GoodBaseWeb.BrandTest do
  # Not async: the brand is application config, which is global.
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures

  setup do
    original = Application.fetch_env(:goodbase_web, :brand)

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:goodbase_web, :brand, value)
        :error -> Application.delete_env(:goodbase_web, :brand)
      end
    end)
  end

  defp page(conn, path), do: conn |> get(path) |> html_response(200) |> LazyHTML.from_document()
  defp text(html, selector), do: html |> LazyHTML.query(selector) |> LazyHTML.text()
  defp count(html, selector), do: html |> LazyHTML.query(selector) |> Enum.count()

  test "the page title, top bar and sidebar show the configured name and mark", %{conn: conn} do
    Application.put_env(:goodbase_web, :brand, name: "Acme", mark: "AC")
    user = user_fixture()
    account = account_fixture()
    account_user_fixture(user, account, :member)

    home = page(conn, "/")
    # A page without a title shows only the name, not "Acme · Acme".
    assert text(home, "title") == "Acme"
    assert text(page(conn, "/users/log-in"), "title") == "Log in · Acme"
    assert count(home, ~s|#root-menu a[aria-label="Acme home"]|) == 1
    assert text(home, "#root-menu .brand-mark") == "AC"

    dashboard = page(log_in_user(conn, user), "/dashboard/accounts/#{account.slug}")
    assert text(dashboard, "title") =~ "· Acme"
    assert text(dashboard, "#sidebar .brand-mark") == "AC"
    assert text(dashboard, "#sidebar") =~ "Acme"
    refute text(dashboard, "#sidebar") =~ "GoodBase"
  end

  test "a logo replaces the mark", %{conn: conn} do
    Application.put_env(:goodbase_web, :brand, name: "Acme", logo: "/images/logo.svg")

    home = page(conn, "/")
    assert count(home, ~s|#root-menu img[src="/images/logo.svg"][alt=""]|) == 1
    assert count(home, "#root-menu .brand-mark") == 0
  end

  test "an unset brand falls back to GoodBase", %{conn: conn} do
    Application.delete_env(:goodbase_web, :brand)

    home = page(conn, "/")
    assert text(home, "#root-menu .brand-mark") == "GB"
    assert count(home, ~s|#root-menu a[aria-label="GoodBase home"]|) == 1
  end
end

defmodule GoodBaseWeb.Admin.CachesLiveTest do
  use GoodBaseWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias GoodBase.Accounts.User
  alias GoodBase.Caches.{Namespace, Spec}
  alias GoodBase.Repo
  alias GoodBase.Settings.Override

  setup do
    original = Application.get_env(:goodbase, GoodBase.Caches)
    clear_shared_caches()

    on_exit(fn ->
      if is_nil(original),
        do: Application.delete_env(:goodbase, GoodBase.Caches),
        else: Application.put_env(:goodbase, GoodBase.Caches, original)

      clear_shared_caches()
    end)

    :ok
  end

  defp clear_shared_caches do
    _ = Boruta.Cache.delete_all()

    for {key, _value} <- GoodBase.Settings.Cache.all() do
      GoodBase.Settings.Cache.delete(key)
    end
  end

  describe "access" do
    test "signed-out users go to login", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/users/log-in"}}} = live(conn, ~p"/admin/caches")
    end

    test "non-superadmins get a 404", %{conn: conn} do
      %{conn: conn} = register_and_log_in_user(%{conn: conn})
      assert_error_sent 404, fn -> get(conn, ~p"/admin/caches") end
    end
  end

  describe "admin console" do
    setup :register_and_log_in_superadmin

    test "renders all upstream caches in the rail and displays node context", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/admin/caches")

      assert html =~ "Application cache"
      assert has_element?(view, "#cache-nav-app")
      assert has_element?(view, "#cache-nav-oauth")
      assert has_element?(view, "#cache-nav-settings")
      assert has_element?(view, "#caches-node", to_string(node()))
      assert has_element?(view, "#caches-settings-link")
    end

    test "shows bypass notice and disables flush for a cache in bypass mode", %{conn: conn} do
      dyn_name = Module.concat(__MODULE__, :"Bypass#{System.unique_integer([:positive])}")
      start_supervised!({GoodBase.Cache, name: dyn_name, bypass_mode: true})

      Application.put_env(:goodbase, GoodBase.Caches,
        caches: [
          [
            id: "bypass_demo",
            name: "Bypass cache",
            kind: :nebulex,
            module: GoodBase.Cache,
            dynamic_name: dyn_name
          ]
        ]
      )

      {:ok, view, _html} = live(conn, ~p"/admin/caches?cache=bypass_demo")

      assert has_element?(view, "#cache-bypass-notice")
      assert has_element?(view, "#cache-flush[disabled]")
    end

    test "manages the redacted OAuth cache without leaking token values", %{conn: conn} do
      secret_token = "boruta_live_token_should_never_render"
      Boruta.Cache.put!({Boruta.Oauth.Token, :value, secret_token}, %{value: secret_token})
      Boruta.Cache.put!({Boruta.Oauth.Scope, :all}, ["mcp:read"])

      {:ok, view, html} = live(conn, ~p"/admin/caches?cache=oauth")

      assert has_element?(view, "#cache-redacted-notice")
      refute has_element?(view, "#cache-entries-panel")
      refute html =~ secret_token

      assert has_element?(view, "#cache-namespace-tokens", "1")
      assert has_element?(view, "#cache-namespace-scopes", "1")

      view |> element("#clear-namespace-tokens") |> render_click()
      assert has_element?(view, "#confirm-clear-namespace")
      view |> element("#confirm-clear-namespace-confirm") |> render_click()

      assert has_element?(view, "#cache-namespace-tokens", "0")
      assert has_element?(view, "#cache-namespace-scopes", "1")

      view |> element("#cache-flush") |> render_click()
      assert has_element?(view, "#confirm-flush-cache")
      view |> element("#confirm-flush-cache-confirm") |> render_click()

      assert has_element?(view, "#cache-namespace-scopes", "0")
    end

    test "browses, inspects, and reloads the Settings cache from database", %{conn: conn} do
      Repo.insert!(%Override{key: "brand:name", value: %{"value" => "AdminReloaded"}})

      {:ok, view, _html} = live(conn, ~p"/admin/caches?cache=settings")

      assert has_element?(view, "#cache-reload")
      refute has_element?(view, "#cache-flush")
      assert has_element?(view, "#cache-entries-empty")

      view |> element("#cache-reload") |> render_click()

      assert has_element?(view, "#cache-entries", "brand:name")

      view |> element(~s(button[aria-label="Inspect brand:name"])) |> render_click()
      assert has_element?(view, "#cache-entry-sheet")
      assert has_element?(view, "#cache-entry-value", "AdminReloaded")
      refute has_element?(view, "#sheet-evict-entry")
    end

    test "browses, filters, inspects, evicts, clears namespace, and flushes an inspectable Nebulex cache",
         %{conn: conn} do
      dyn_name = Module.concat(__MODULE__, :"Cache#{System.unique_integer([:positive])}")
      start_supervised!({GoodBase.Cache, name: dyn_name, bypass_mode: false})

      spec = %Spec{
        id: "demo",
        name: "Demo cache",
        description: "Dynamic cache for LiveView testing",
        kind: :nebulex,
        module: GoodBase.Cache,
        dynamic_name: dyn_name,
        inspectable?: true,
        clearable?: true,
        namespaces: [
          %Namespace{id: "feature_flags", label: "Feature flags", match: :feature_flag},
          %Namespace{id: "oauth_metadata", label: "OAuth metadata", match: :oauth_metadata}
        ]
      }

      Application.put_env(:goodbase, GoodBase.Caches, caches: [spec])

      GoodBase.Cache.with_dynamic_cache(dyn_name, fn ->
        GoodBase.Cache.put!({:feature_flag, "dark_mode"}, %{enabled: true, secret: "hidden_val"},
          ttl: :timer.minutes(5)
        )

        GoodBase.Cache.put!({:feature_flag, "billing_v2"}, %{enabled: false},
          ttl: :timer.minutes(5)
        )

        GoodBase.Cache.put!({:oauth_metadata, "https://client.example/meta"}, %{client: "ok"},
          ttl: :timer.minutes(2)
        )

        GoodBase.Cache.put!("adhoc:temp", "ephemeral")
      end)

      {:ok, view, _html} = live(conn, ~p"/admin/caches?cache=demo")

      assert has_element?(view, "#cache-entries", ~s({:feature_flag, "dark_mode"}))
      assert has_element?(view, "#cache-entries", ~s({:feature_flag, "billing_v2"}))

      assert has_element?(
               view,
               "#cache-entries",
               ~s({:oauth_metadata, "https://client.example/meta"})
             )

      view
      |> form("#cache-entry-filter-form", q: "dark_mode", namespace: "")
      |> render_change()

      assert has_element?(view, "#cache-entries", ~s({:feature_flag, "dark_mode"}))
      refute has_element?(view, "#cache-entries", ~s({:feature_flag, "billing_v2"}))

      view
      |> element(~s(button[aria-label='Inspect {:feature_flag, "dark_mode"}']))
      |> render_click()

      assert has_element?(view, "#cache-entry-sheet")
      assert has_element?(view, "#cache-entry-redacted-notice")
      sheet_html = render(view)
      assert sheet_html =~ "[REDACTED]"
      refute sheet_html =~ "hidden_val"

      view |> element("#sheet-evict-entry") |> render_click()
      assert has_element?(view, "#confirm-delete-entry")

      render_click(view, "close_inspect", %{})
      assert has_element?(view, "#cache-entry-sheet")

      view |> element("#confirm-delete-entry-confirm") |> render_click()

      refute has_element?(view, "#cache-entry-sheet")
      refute has_element?(view, "#cache-entries", ~s({:feature_flag, "dark_mode"}))

      view |> element("#cache-clear-filters") |> render_click()
      assert has_element?(view, "#cache-entries", ~s({:feature_flag, "billing_v2"}))

      assert has_element?(
               view,
               "#cache-entries",
               ~s({:oauth_metadata, "https://client.example/meta"})
             )

      view
      |> form("#cache-entry-filter-form", q: "", namespace: "other")
      |> render_change()

      view |> element("#clear-namespace-other") |> render_click()
      view |> element("#confirm-clear-namespace-confirm") |> render_click()
      assert has_element?(view, ~s(#cache-entry-namespace option[value="other"][selected]))

      view |> element("#cache-clear-filters") |> render_click()

      view |> element("#clear-namespace-feature_flags") |> render_click()
      view |> element("#confirm-clear-namespace-confirm") |> render_click()

      refute has_element?(view, "#cache-entries", ~s({:feature_flag, "billing_v2"}))

      assert has_element?(
               view,
               "#cache-entries",
               ~s({:oauth_metadata, "https://client.example/meta"})
             )

      view |> element("#cache-flush") |> render_click()
      view |> element("#confirm-flush-cache-confirm") |> render_click()

      assert has_element?(view, "#cache-entries-empty")
    end

    test "redirects an open session after superadmin privileges are revoked", %{
      conn: conn,
      user: superadmin
    } do
      {:ok, view, _html} = live(conn, ~p"/admin/caches?cache=settings")

      Repo.update_all(from(u in User, where: u.id == ^superadmin.id), set: [superadmin: false])

      view |> element("#caches-refresh") |> render_click()
      assert_redirect(view, ~p"/")
    end
  end
end

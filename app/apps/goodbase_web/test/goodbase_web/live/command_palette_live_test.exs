defmodule GoodBaseWeb.CommandPaletteLiveTest do
  use GoodBaseWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import GoodBase.AccountsFixtures
  import Phoenix.LiveViewTest

  alias GoodBaseWeb.CommandPalette.{Command, Context}
  alias GoodBaseWeb.CommandPaletteLive

  defmodule ShopProvider do
    @behaviour GoodBaseWeb.CommandPalette.Provider

    @impl true
    def commands(%Context{account: account}) do
      slug_label = if account, do: account.slug, else: "none"

      [
        %Command{
          id: "orders",
          title: "Orders (#{slug_label})",
          group: "Shop",
          icon: "hero-shopping-bag-mini",
          keywords: ["sales"],
          navigate: "/users/settings"
        },
        %Command{
          id: "export-csv",
          title: "Export CSV",
          group: "Shop",
          href: "/dashboard",
          method: :get
        },
        %Command{
          id: "act-ok",
          title: "Silent action",
          group: "Actions",
          run: fn _ctx -> :ok end
        },
        %Command{
          id: "act-msg",
          title: "Toast action",
          group: "Actions",
          run: fn _ctx -> {:ok, "Inventory synced."} end
        },
        %Command{
          id: "act-nav",
          title: "Navigate action",
          group: "Actions",
          run: fn _ctx -> {:navigate, "/users/settings"} end
        },
        %Command{
          id: "act-err",
          title: "Error action",
          group: "Actions",
          run: fn _ctx -> {:error, "Inventory lock held."} end
        },
        %Command{
          id: "act-raise",
          title: "Raising action",
          group: "Actions",
          run: fn _ctx -> raise "internal db detail" end
        }
      ]
    end

    @impl true
    def search(query, %Context{account: account}) do
      slug_label = if account, do: account.slug, else: "none"

      [
        %Command{
          id: "order-1042",
          title: "#1042",
          subtitle: "Query #{query} (#{slug_label})",
          group: "Orders",
          navigate: "/dashboard"
        }
      ]
    end
  end

  defmodule RaisingProvider do
    @behaviour GoodBaseWeb.CommandPalette.Provider

    @impl true
    def commands(_ctx), do: raise("provider commands crashed")

    @impl true
    def search(_query, _ctx), do: raise("provider search crashed")
  end

  defmodule SlowProvider do
    @behaviour GoodBaseWeb.CommandPalette.Provider

    @impl true
    def commands(_ctx) do
      Process.sleep(5_000)
      [%Command{id: "too-late", title: "Too late", navigate: "/late"}]
    end

    @impl true
    def search(_query, _ctx) do
      Process.sleep(5_000)
      [%Command{id: "too-late-search", title: "Too late", navigate: "/late"}]
    end
  end

  defmodule GatedSearchProvider do
    @behaviour GoodBaseWeb.CommandPalette.Provider

    @impl true
    def commands(_ctx), do: []

    @impl true
    def search("first", _ctx) do
      if test_pid = Application.get_env(:goodbase_web, :command_palette_test_pid) do
        send(test_pid, {:search_started, "first", self()})

        receive do
          :continue -> :ok
        after
          2_000 -> :ok
        end
      end

      [
        %Command{
          id: "stale",
          title: "Stale Record",
          group: "Orders",
          navigate: "/stale"
        }
      ]
    end

    def search("second", _ctx) do
      [
        %Command{
          id: "fresh",
          title: "Fresh Record",
          group: "Orders",
          navigate: "/fresh"
        }
      ]
    end
  end

  setup do
    previous_palette = Application.fetch_env(:goodbase_web, :command_palette)

    on_exit(fn ->
      case previous_palette do
        {:ok, value} -> Application.put_env(:goodbase_web, :command_palette, value)
        :error -> Application.delete_env(:goodbase_web, :command_palette)
      end
    end)

    user = user_fixture()
    account = account_fixture(%{name: "Acme Corp"})
    account_user_fixture(user, account, :owner)

    {:ok, user: user, account: account}
  end

  test "config provider contributes links, actions, and async search results", %{
    conn: conn,
    user: user,
    account: account
  } do
    Application.put_env(:goodbase_web, :command_palette, providers: [ShopProvider])

    {:ok, view, _html} =
      conn |> log_in_user(user) |> live_isolated(CommandPaletteLive)

    refute has_element?(view, "#command-palette-dialog")

    render_hook(view, "open", %{"account_slug" => account.slug, "has_live_view" => true})

    assert has_element?(view, "#command-palette-dialog[role='dialog'][aria-modal='true']")
    assert has_element?(view, "#command-palette-input[role='combobox']")
    assert has_element?(view, "#command-palette-listbox[role='listbox']")
    # Built-in entries appear alongside the configured provider
    assert render(view) =~ "Dashboard"
    assert render(view) =~ "Sign out"
    assert render(view) =~ "Orders (#{account.slug})"

    # 1-char query filters commands without calling search/2
    render_hook(view, "search", %{"query" => "o"})
    refute render(view) =~ "#1042"

    # >= 2-char query invokes search/2 asynchronously
    render_hook(view, "search", %{"query" => "ord"})
    assert eventually_contains?(view, "#1042")
    assert render(view) =~ "Query ord (#{account.slug})"
  end

  test "drops stale search results when the query changes", %{
    conn: conn,
    user: user,
    account: account
  } do
    Application.put_env(:goodbase_web, :command_palette_test_pid, self())
    on_exit(fn -> Application.delete_env(:goodbase_web, :command_palette_test_pid) end)

    Application.put_env(:goodbase_web, :command_palette,
      builtin: false,
      providers: [GatedSearchProvider]
    )

    {:ok, view, _html} =
      conn |> log_in_user(user) |> live_isolated(CommandPaletteLive)

    render_hook(view, "open", %{"account_slug" => account.slug, "has_live_view" => true})
    render_hook(view, "search", %{"query" => "first"})
    assert_receive {:search_started, "first", first_pid}, 1_000

    render_hook(view, "search", %{"query" => "second"})
    send(first_pid, :continue)

    assert eventually_contains?(view, "Fresh Record")
    refute render(view) =~ "Stale Record"
  end

  test "handles all four action return shapes and raising actions", %{
    conn: conn,
    user: user,
    account: account
  } do
    Application.put_env(:goodbase_web, :command_palette,
      builtin: false,
      providers: [ShopProvider]
    )

    {:ok, view, _html} =
      conn |> log_in_user(user) |> live_isolated(CommandPaletteLive)

    # 1. :ok -> closes palette, no flash
    render_hook(view, "open", %{"account_slug" => account.slug, "has_live_view" => true})
    render_hook(view, "select", %{"id" => "cmd:0:act-ok"})
    refute has_element?(view, "#command-palette-dialog")
    Process.sleep(30)
    refute has_element?(view, "#command-palette-flash-info")
    refute has_element?(view, "#command-palette-flash-error")

    # 2. {:ok, msg} -> info toast
    render_hook(view, "open", %{"account_slug" => account.slug, "has_live_view" => true})
    render_hook(view, "select", %{"id" => "cmd:0:act-msg"})
    refute has_element?(view, "#command-palette-dialog")
    assert eventually_has_element?(view, "#command-palette-flash-info")
    assert render(view) =~ "Inventory synced."

    # 3. {:error, msg} -> error toast
    render_hook(view, "open", %{"account_slug" => account.slug, "has_live_view" => true})
    render_hook(view, "select", %{"id" => "cmd:0:act-err"})
    assert eventually_has_element?(view, "#command-palette-flash-error")
    assert render(view) =~ "Inventory lock held."

    # 4. raising action -> logged and generic error toast (does not leak exception text)
    log =
      capture_log(fn ->
        render_hook(view, "open", %{"account_slug" => account.slug, "has_live_view" => true})
        render_hook(view, "select", %{"id" => "cmd:0:act-raise"})
        assert eventually_contains?(view, "Something went wrong.")
        refute render(view) =~ "internal db detail"
      end)

    assert log =~ "internal db detail"

    # 5. {:navigate, path} -> navigates
    render_hook(view, "open", %{"account_slug" => account.slug, "has_live_view" => true})
    render_hook(view, "select", %{"id" => "cmd:0:act-nav"})
    assert_redirect(view, "/users/settings")
  end

  test "raising and slow providers do not break the palette", %{
    conn: conn,
    user: user,
    account: account
  } do
    Application.put_env(:goodbase_web, :command_palette,
      builtin: false,
      read_timeout: 60,
      providers: [ShopProvider, RaisingProvider, SlowProvider]
    )

    {:ok, view, _html} =
      conn |> log_in_user(user) |> live_isolated(CommandPaletteLive)

    log =
      capture_log(fn ->
        render_hook(view, "open", %{"account_slug" => account.slug, "has_live_view" => true})
        assert render(view) =~ "Orders (#{account.slug})"
        refute render(view) =~ "Too late"

        render_hook(view, "search", %{"query" => "ord"})
        assert eventually_contains?(view, "#1042")
        # Wait for the 60ms slow search timeout to fire and clean up
        Process.sleep(100)
        _ = render(view)
        refute render(view) =~ "Too late"
      end)

    assert log =~ "RaisingProvider"
    assert log =~ "SlowProvider"
  end

  test "choice lookup ignores unknown entry IDs", %{conn: conn, user: user, account: account} do
    Application.put_env(:goodbase_web, :command_palette,
      builtin: false,
      providers: [ShopProvider]
    )

    {:ok, view, _html} =
      conn |> log_in_user(user) |> live_isolated(CommandPaletteLive)

    render_hook(view, "open", %{"account_slug" => account.slug, "has_live_view" => true})
    render_hook(view, "select", %{"id" => "cmd:99:does-not-exist"})

    # Palette remains open and unharmed
    assert has_element?(view, "#command-palette-dialog")
    refute has_element?(view, "#command-palette-flash-error")
  end

  test "refuses a foreign account slug and passes account: nil to providers", %{
    conn: conn,
    user: user
  } do
    foreign_owner = user_fixture()
    foreign_account = account_fixture(%{name: "Secret Foreign Co"})
    account_user_fixture(foreign_owner, foreign_account, :owner)

    Application.put_env(:goodbase_web, :command_palette,
      builtin: false,
      providers: [ShopProvider]
    )

    {:ok, view, _html} =
      conn |> log_in_user(user) |> live_isolated(CommandPaletteLive)

    render_hook(view, "open", %{"account_slug" => foreign_account.slug, "has_live_view" => true})
    html = render(view)
    assert html =~ "Orders (none)"
    refute html =~ foreign_account.slug
  end

  test "navigate uses live redirect with a main LiveView and full redirect without one", %{
    conn: conn,
    user: user,
    account: account
  } do
    Application.put_env(:goodbase_web, :command_palette,
      builtin: false,
      providers: [ShopProvider]
    )

    {:ok, view1, _html} =
      conn |> log_in_user(user) |> live_isolated(CommandPaletteLive)

    render_hook(view1, "open", %{"account_slug" => account.slug, "has_live_view" => true})

    assert {:error, {:live_redirect, %{to: "/users/settings"}}} =
             render_hook(view1, "select", %{"id" => "cmd:0:orders"})

    {:ok, view2, _html} =
      conn |> log_in_user(user) |> live_isolated(CommandPaletteLive)

    render_hook(view2, "open", %{"account_slug" => account.slug, "has_live_view" => false})

    assert {:error, {:redirect, %{to: "/users/settings"}}} =
             render_hook(view2, "select", %{"id" => "cmd:0:orders"})
  end

  test "href target pushes command-palette:visit event with method", %{
    conn: conn,
    user: user,
    account: account
  } do
    Application.put_env(:goodbase_web, :command_palette, providers: [])

    {:ok, view, _html} =
      conn |> log_in_user(user) |> live_isolated(CommandPaletteLive)

    render_hook(view, "open", %{"account_slug" => account.slug, "has_live_view" => true})
    render_hook(view, "select", %{"id" => "cmd:0:sign-out"})

    assert_push_event(view, "command-palette:visit", %{
      href: "/users/log-out",
      method: "delete"
    })
  end

  test "builtin: false omits Goodbase built-in commands", %{
    conn: conn,
    user: user,
    account: account
  } do
    Application.put_env(:goodbase_web, :command_palette,
      builtin: false,
      providers: [ShopProvider]
    )

    {:ok, view, _html} =
      conn |> log_in_user(user) |> live_isolated(CommandPaletteLive)

    render_hook(view, "open", %{"account_slug" => account.slug, "has_live_view" => true})
    html = render(view)
    assert html =~ "Orders (#{account.slug})"
    refute html =~ "Sign out"
    refute html =~ "Dashboard"
  end

  defp eventually_contains?(view, text, attempts \\ 30) do
    cond do
      render(view) =~ text ->
        true

      attempts == 0 ->
        false

      true ->
        Process.sleep(15)
        eventually_contains?(view, text, attempts - 1)
    end
  end

  defp eventually_has_element?(view, selector, attempts \\ 30) do
    cond do
      has_element?(view, selector) ->
        true

      attempts == 0 ->
        false

      true ->
        Process.sleep(15)
        eventually_has_element?(view, selector, attempts - 1)
    end
  end
end

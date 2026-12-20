defmodule GoodBaseWeb.CommandPaletteExtensibilityTest do
  use GoodBaseWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  alias GoodBaseWeb.CommandPalette
  alias GoodBaseWeb.CommandPalette.Command
  alias GoodBaseWeb.CommandPaletteLive

  def commands(_),
    do: [%Command{id: "copy", title: "Copy", js_event: "app:copy", js_detail: %{text: "ok"}}]

  setup :register_and_log_in_user

  setup do
    for key <- [:command_palette, :extra_command_palette_providers] do
      old = Application.fetch_env(:goodbase_web, key)

      on_exit(fn ->
        case old do
          :error -> Application.delete_env(:goodbase_web, key)
          {:ok, previous} -> Application.put_env(:goodbase_web, key, previous)
        end
      end)
    end

    Application.put_env(:goodbase_web, :extra_command_palette_providers,
      app: __MODULE__,
      removed: false
    )

    :ok
  end

  test "only a selected provider command dispatches a browser event", %{conn: conn} do
    Application.put_env(:goodbase_web, :command_palette, builtin: false)
    assert CommandPalette.providers() == [__MODULE__]
    refute Command.valid?(%{hd(commands(nil)) | navigate: "/"})
    {:ok, view, _} = live_isolated(conn, CommandPaletteLive)
    render_hook(view, "open", %{"has_live_view" => true})
    render_hook(view, "select", %{"id" => "cmd:0:copy"})
    assert_push_event(view, "app:copy", %{text: "ok"})
  end

  test "disabled palettes hide the trigger and mount", %{conn: conn} do
    Application.put_env(:goodbase_web, :command_palette, enabled: false)
    refute CommandPalette.enabled?()
    refute html_response(get(conn, ~p"/users/settings"), 200) =~ "command-palette"
  end
end

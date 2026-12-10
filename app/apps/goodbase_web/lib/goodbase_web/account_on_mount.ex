defmodule GoodBaseWeb.AccountOnMount do
  @moduledoc """
  Runs the `on_mount` hooks named in `config :goodbase_web, :account_on_mount`
  in every LiveView under `account_scope/2` (see `GoodBaseWeb.BrowserRouter`),
  upstream's account pages and a user app's alike. A keyword list of
  `key: Module` or `key: {Module, arg}`, run in that order, as `on_mount`
  would run them:

      config :goodbase_web, :account_on_mount,
        page_views: {MyAppWeb.PageViews, :track}

  They run after the account is loaded, so a hook sees `@current_scope` and
  `@current_account` for a member. A hook returns `{:cont, socket}` or
  `{:halt, socket}`; a halt stops the rest. A hook that should run on every
  LiveView navigation, not only on mount, attaches a `:handle_params` hook
  with `Phoenix.LiveView.attach_hook/4`. Keyword config merges by key;
  `key: false` removes a hook.

  The config is read on each mount, so the upstream app never depends on a
  user app at compile time.
  """

  @doc false
  def on_mount(:default, params, session, socket) do
    Enum.reduce_while(hooks(), {:cont, socket}, fn {module, arg}, {:cont, socket} ->
      case module.on_mount(arg, params, session, socket) do
        {:cont, socket} -> {:cont, {:cont, socket}}
        {:halt, socket} -> {:halt, {:halt, socket}}
      end
    end)
  end

  defp hooks do
    for {_key, entry} <- Application.get_env(:goodbase_web, :account_on_mount, []),
        entry not in [nil, false] do
      case entry do
        {module, arg} -> {module, arg}
        module -> {module, :default}
      end
    end
  end
end

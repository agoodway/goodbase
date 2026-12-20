defmodule UserAppWeb.AccountHook do
  @moduledoc "A user app's account `on_mount` hook, named in `config :goodbase_web, :account_on_mount`."
  import Phoenix.Component, only: [assign: 3]

  def on_mount(:halt, _params, _session, socket),
    do: {:halt, Phoenix.LiveView.redirect(socket, to: "/")}

  def on_mount(label, _params, _session, socket) do
    hooked = Map.get(socket.assigns, :hooked, [])

    {:cont,
     assign(socket, :hooked, hooked ++ ["#{label}:#{socket.assigns.current_account.slug}"])}
  end
end

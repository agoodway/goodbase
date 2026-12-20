defmodule AcmeNative.ItemsLive do
  use GoodBaseWeb, :live_view

  def mount(params, _, socket),
    do: {:ok, assign(socket, id: params["id"], count: 0, active_nav: :native)}

  def handle_event("count", _, socket), do: {:noreply, update(socket, :count, &(&1 + 1))}

  def handle_info({:load, caller}, socket) do
    {:noreply,
     start_async(socket, :load, fn ->
       send(caller, {:loading, self()})

       receive do
         :finish -> caller
       end
     end)}
  end

  def handle_async(:load, {:ok, caller}, socket) do
    send(caller, :delivered)
    {:noreply, socket}
  end

  def render(assigns) do
    ~H"""
    <.header>Native items</.header>
    <div id="native-items" class="native-items" phx-hook="NativeItems">
      <.link :if={!@id} navigate={"/dashboard/accounts/#{@current_account.slug}/native/1"}>First item</.link>
      <span :if={@id}>Item {@id}</span>
      <.button phx-click="count">Count {@count}</.button>
    </div>
    """
  end
end

defmodule AcmeNative.Browser do
  @moduledoc false
  use GoodBaseWeb.BrowserRouter

  account_scope AcmeNative do
    live("/native", ItemsLive, :index)
    live("/native/:id", ItemsLive, :show)
  end

  def assets do
    [
      %{
        kind: :assets,
        key: "native",
        capability: nil,
        options: %{js: ["assets/NativeItems.js"], css: ["assets/items.css"]}
      }
    ]
  end

  def registrations do
    path = "/dashboard/accounts/:account_slug/native"

    [
      %{
        kind: :browser_router,
        key: "native",
        capability: "browse",
        owns: true,
        options: %{module: __MODULE__, prefix: path}
      },
      %{
        kind: :navigation,
        key: "native",
        capability: "browse",
        options: %{
          path: path,
          permission: "plugins:view",
          section: :acme,
          section_label: "Acme",
          item: :native,
          label: "Native items",
          icon: "hero-list-bullet",
          order: 1
        }
      }
    ]
  end
end

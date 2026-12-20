defmodule UserAppWeb.AccountSectionComponent do
  @moduledoc false
  use GoodBaseWeb, :live_component

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:saved_plan, fn -> "starter" end)}
  end

  @impl true
  def handle_event("upgrade", _params, socket) do
    send(
      self(),
      {:account_section_flash, :info, "Plan updated for #{socket.assigns.account.name}."}
    )

    send(self(), :account_updated)
    {:noreply, assign(socket, :saved_plan, "enterprise")}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id}>
      <.panel id="user-app-billing-section" title="Billing">
        <p id="user-app-billing-account">{@account.slug}</p>
        <p id="user-app-billing-plan">{@saved_plan}</p>
        <.button id="user-app-upgrade-btn" type="button" phx-click="upgrade" phx-target={@myself}>
          Upgrade plan
        </.button>
      </.panel>
    </div>
    """
  end
end

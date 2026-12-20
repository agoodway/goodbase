defmodule UserAppWeb.AccountSummarySection do
  @moduledoc false
  use GoodBaseWeb, :html

  attr :account, :map, required: true
  attr :current_scope, :map, required: true

  def section(assigns) do
    ~H"""
    <.panel id="user-app-summary-section" title="Summary">
      <p id="user-app-summary-actor">{@current_scope.user.email}</p>
      <p id="user-app-summary-account">{@account.name}</p>
    </.panel>
    """
  end
end

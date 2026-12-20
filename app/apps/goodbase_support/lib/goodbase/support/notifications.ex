defmodule GoodBase.Support.Notifications do
  @moduledoc """
  Account notification kinds for `apps/goodbase_support`. List this module under
  `config :goodbase, GoodBase.Notifications, sources: [...]`.
  """
  @behaviour GoodBase.Notifications.Source

  alias GoodBase.Authorization
  alias GoodBase.Notifications.Kind
  alias GoodBase.Support.Tickets

  @impl true
  @doc "Returns `\"support\"`."
  @spec key() :: String.t()
  def key, do: "support"

  @impl true
  @doc "Returns the group heading."
  @spec name() :: String.t()
  def name, do: "Support"

  @impl true
  @doc "Returns the support notification kinds."
  @spec kinds() :: [Kind.t()]
  def kinds do
    [
      %Kind{
        name: "support:ticket_replied",
        label: "Support replied to your ticket",
        description: "A support operator posted a public reply on one of your tickets.",
        permission: "support:view",
        defaults: %{in_app: :immediate, email: :immediate, push: :immediate}
      },
      %Kind{
        name: "support:ticket_status_changed",
        label: "Your support ticket status changed",
        description: "A support ticket was marked resolved or closed.",
        permission: "support:view",
        defaults: %{in_app: :immediate, email: :digest}
      }
    ]
  end

  @impl true
  @doc "Renders a support notification for its reader, re-checking ticket access."
  def render(%{kind: "support:ticket_replied", params: params}, scope) do
    number = params["ticket_number"] || "ticket"
    subject = params["subject"] || "Support ticket"
    body = params["preview"]

    %{
      title: "Support replied to #{number}: #{subject}",
      body: body,
      path: ticket_path(params["ticket_id"], scope)
    }
  end

  def render(%{kind: "support:ticket_status_changed", params: params}, scope) do
    number = params["ticket_number"] || "ticket"
    status = params["status"] || "updated"
    subject = params["subject"] || "Support ticket"

    %{
      title: "#{number} marked #{status}",
      body: subject,
      path: ticket_path(params["ticket_id"], scope)
    }
  end

  def render(_notification, _scope) do
    %{title: "Support update", body: nil, path: nil}
  end

  defp ticket_path(ticket_id, scope) when is_binary(ticket_id) do
    if scope.account != nil and Authorization.can?(scope, "support:view") do
      case Tickets.get_customer_ticket(scope, ticket_id) do
        {:ok, _ticket} -> "/dashboard/accounts/#{scope.account.slug}/support/tickets/#{ticket_id}"
        _ -> nil
      end
    end
  end

  defp ticket_path(_ticket_id, _scope), do: nil
end

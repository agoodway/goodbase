defmodule GoodBase.Support.Emails do
  @moduledoc """
  Routes support notifications and emails through `GoodBase.Notifications` (for
  account members) and `GoodBase.EmailTemplates` (for guest requesters and
  admin alerts), avoiding duplicate emails for the same event.
  """

  alias GoodBase.Accounts.{Account, Scope}
  alias GoodBase.EmailTemplates
  alias GoodBase.EmailTemplates.Catalog, as: EmailCatalog
  alias GoodBase.Notifications
  alias GoodBase.Notifications.Catalog, as: NotifCatalog
  alias GoodBase.Repo
  alias GoodBase.Support.{Session, Ticket, TicketEntry}

  @doc "Delivers ticket creation confirmation and optional admin alert."
  @spec on_ticket_created(Ticket.t()) :: :ok
  def on_ticket_created(%Ticket{} = ticket) do
    formatted = Ticket.formatted_number(ticket)
    ticket_url = customer_ticket_url(ticket)

    if is_binary(ticket.requester_email) and ticket.requester_email != "" do
      deliver_template("support:ticket_created", ticket.requester_email, %{
        "ticket" => %{
          "number" => formatted,
          "subject" => ticket.subject,
          "description" => ticket.description,
          "status" => Atom.to_string(ticket.status)
        },
        "ticket_url" => ticket_url
      })
    end

    send_admin_alert(
      "New ticket #{formatted}: #{ticket.subject}",
      ticket.description,
      admin_url("/admin/support/tickets/#{ticket.id}")
    )

    :ok
  end

  @doc """
  Notifies the ticket requester of a public admin reply: via
  `GoodBase.Notifications` for account members (in-app + email preference), or
  directly via `support:ticket_reply` for guest/no-account requesters.
  """
  @spec on_ticket_reply(Ticket.t(), TicketEntry.t(), Scope.t()) :: :ok
  def on_ticket_reply(%Ticket{} = ticket, %TicketEntry{visibility: :public} = entry, scope) do
    formatted = Ticket.formatted_number(ticket)

    cond do
      ticket.account_id != nil and ticket.requester_user_id != nil and
          MapSet.member?(NotifCatalog.names(), "support:ticket_replied") ->
        Notifications.notify(
          ticket.account_id,
          "support:ticket_replied",
          [ticket.requester_user_id],
          subject: {"support_ticket", ticket.id},
          params: %{
            "ticket_id" => ticket.id,
            "ticket_number" => formatted,
            "subject" => ticket.subject,
            "preview" => String.slice(entry.body || "", 0, 200)
          },
          actor_user_id: scope.user.id
        )

        :ok

      is_binary(ticket.requester_email) and ticket.requester_email != "" ->
        deliver_template("support:ticket_reply", ticket.requester_email, %{
          "ticket" => %{
            "number" => formatted,
            "subject" => ticket.subject,
            "description" => ticket.description,
            "status" => Atom.to_string(ticket.status)
          },
          "reply" => %{"body" => entry.body || ""}
        })

      true ->
        :ok
    end
  end

  def on_ticket_reply(_ticket, _entry, _scope), do: :ok

  @doc "Notifies the requester when a ticket is resolved or closed."
  @spec on_ticket_status_changed(Ticket.t(), Ticket.t(), Scope.t()) :: :ok
  def on_ticket_status_changed(_before_ticket, %Ticket{} = ticket, scope) do
    formatted = Ticket.formatted_number(ticket)
    status_str = Atom.to_string(ticket.status)

    cond do
      ticket.account_id != nil and ticket.requester_user_id != nil and
          MapSet.member?(NotifCatalog.names(), "support:ticket_status_changed") ->
        Notifications.notify(
          ticket.account_id,
          "support:ticket_status_changed",
          [ticket.requester_user_id],
          subject: {"support_ticket", ticket.id},
          params: %{
            "ticket_id" => ticket.id,
            "ticket_number" => formatted,
            "subject" => ticket.subject,
            "status" => status_str
          },
          actor_user_id: scope.user.id
        )

        :ok

      is_binary(ticket.requester_email) and ticket.requester_email != "" ->
        deliver_template("support:ticket_resolved", ticket.requester_email, %{
          "ticket" => %{
            "number" => formatted,
            "subject" => ticket.subject,
            "description" => ticket.description,
            "status" => status_str
          }
        })

      true ->
        :ok
    end
  end

  @doc "Alerts the configured admin email when a bot hands a chat session off to a human."
  @spec on_bot_handoff(Session.t(), String.t()) :: :ok
  def on_bot_handoff(%Session{} = session, reason) do
    who = session.visitor_email || session.visitor_name || session.short_code

    send_admin_alert(
      "Chat handoff requested (#{session.short_code})",
      "#{who} was handed off to human support: #{reason}",
      admin_url("/admin/support/chats/#{session.id}")
    )
  end

  @doc "Sends an admin alert email if `config :goodbase_support, :admin_alert_email` is set."
  @spec send_admin_alert(String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def send_admin_alert(title, summary, url) do
    case Application.get_env(:goodbase_support, :admin_alert_email) do
      email when is_binary(email) and email != "" ->
        deliver_template("support:admin_alert", email, %{
          "alert" => %{"title" => title, "summary" => summary},
          "admin_url" => url
        })

      _ ->
        :ok
    end
  end

  @doc "Builds an absolute URL for an admin support path."
  @spec admin_url(String.t()) :: String.t()
  def admin_url(path), do: GoodBaseWeb.Endpoint.url() <> path

  defp customer_ticket_url(%Ticket{account_id: nil}), do: nil

  defp customer_ticket_url(%Ticket{account_id: account_id, id: ticket_id}) do
    case Repo.get(Account, account_id) do
      %Account{slug: slug} ->
        GoodBaseWeb.Endpoint.url() <> "/dashboard/accounts/#{slug}/support/tickets/#{ticket_id}"

      nil ->
        nil
    end
  end

  defp deliver_template(key, recipient, vars) do
    case EmailCatalog.fetch(key) do
      {:ok, _template} ->
        case EmailTemplates.deliver(key, recipient, vars) do
          {:ok, _email} -> :ok
          {:error, reason} -> {:error, reason}
        end

      :error ->
        :ok
    end
  end
end

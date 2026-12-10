defmodule GoodBase.Support.EmailTemplates do
  @moduledoc """
  Liquid email templates for `apps/goodbase_support`. List this module under
  `config :goodbase, GoodBase.EmailTemplates, sources: [...]`.
  """
  @behaviour GoodBase.EmailTemplates.Source

  alias GoodBase.EmailTemplates.Template

  @dir Path.expand("../../../priv/email_templates/support", __DIR__)
  @names ~w(ticket_created ticket_reply ticket_resolved admin_alert)

  for name <- @names, ext <- ~w(subject text html) do
    @external_resource Path.join(@dir, "#{name}.#{ext}.liquid")
  end

  @defaults Map.new(@names, &{&1, Template.read_defaults(@dir, &1)})

  @sample_ticket %{
    "number" => "SUP-1001",
    "subject" => "Billing export timeout",
    "description" => "The monthly CSV export stops after 10,000 rows.",
    "status" => "resolved"
  }

  @impl true
  @doc "Returns `\"support\"`."
  @spec key() :: String.t()
  def key, do: "support"

  @impl true
  @doc "Returns the group heading."
  @spec name() :: String.t()
  def name, do: "Support"

  @impl true
  @doc "Returns the support email templates."
  @spec templates() :: [Template.t()]
  def templates do
    [
      %Template{
        key: "support:ticket_created",
        label: "Ticket created",
        description: "Confirmation sent to the requester when a new support ticket is opened.",
        defaults: @defaults["ticket_created"],
        sample: %{
          "ticket" => @sample_ticket,
          "ticket_url" => "https://example.com/dashboard/accounts/acme/support/tickets/123"
        }
      },
      %Template{
        key: "support:ticket_reply",
        label: "Ticket reply (guest)",
        description: "Sent to anonymous or no-account requesters when an operator replies.",
        defaults: @defaults["ticket_reply"],
        sample: %{
          "ticket" => @sample_ticket,
          "reply" => %{"body" => "We deployed a fix for large exports. Could you try again?"}
        }
      },
      %Template{
        key: "support:ticket_resolved",
        label: "Ticket resolved (guest)",
        description:
          "Sent to anonymous or no-account requesters when a ticket is resolved or closed.",
        defaults: @defaults["ticket_resolved"],
        sample: %{
          "ticket" => @sample_ticket
        }
      },
      %Template{
        key: "support:admin_alert",
        label: "Admin support alert",
        description:
          "Sent to the configured admin alert email on new tickets, bot handoffs, and unanswered chats.",
        defaults: @defaults["admin_alert"],
        sample: %{
          "alert" => %{
            "title" => "Human handoff requested",
            "summary" => "Visitor #1001 asked to speak with an operator."
          },
          "admin_url" => "https://example.com/admin/support"
        }
      }
    ]
  end
end

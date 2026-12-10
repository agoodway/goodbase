defmodule GoodBase.Support.Responder do
  @moduledoc """
  Behaviour for optional automated support chat responders (such as xAI Grok,
  a Jido agent, or a custom webhook bot).

  Configure a responder under `config :goodbase_support, :responder`:

      config :goodbase_support,
        bot_enabled: true,
        responder: [
          module: GoodBase.Support.Responders.Grok,
          model: "grok-4-fast-non-reasoning"
        ]
  """

  alias GoodBase.Accounts.{Account, User}
  alias GoodBase.Support.{Message, Session, Ticket}

  @type context :: %{
          session: Session.t(),
          messages: [Message.t()],
          tickets: [Ticket.t()],
          account: Account.t() | nil,
          user: User.t() | nil,
          on_chunk: (String.t() -> :ok),
          opts: keyword()
        }

  @type action ::
          {:reply, body :: String.t(), metadata :: map()}
          | {:create_ticket, ticket_attrs :: map(), reply_body :: String.t(), metadata :: map()}
          | {:handoff, reason :: String.t(), reply_body :: String.t(), metadata :: map()}
          | :noop

  @doc """
  Computes the responder's next action for `trigger_message` given `context`.

  Streaming adapters invoke `context.on_chunk.(delta)` as text tokens arrive,
  then return the final action tuple to be committed atomically by
  `GoodBase.Support.ResponderRunner`.
  """
  @callback respond(Message.t(), context()) :: {:ok, action()} | {:error, term()}
end

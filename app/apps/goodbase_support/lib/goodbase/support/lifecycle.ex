defmodule GoodBase.Support.Lifecycle do
  @moduledoc """
  Account chat and ticket creation events, and host contributions to the
  responder prompt. Only identifiers cross the hook boundary.
  """
  @behaviour GoodBase.Hooks.Source

  alias GoodBase.Accounts.{Account, Scope}
  alias GoodBase.Hooks
  alias GoodBase.Hooks.{Context, Definition}
  alias GoodBase.Repo
  alias GoodBase.Support.{Session, Ticket, VisitorContext}

  @chat "support.chat.started"
  @ticket "support.ticket.created"

  @impl true
  def hooks do
    [
      event(@chat, "session_id"),
      event(@ticket, "ticket_id"),
      prompt(:account),
      prompt(:installation)
    ]
  end

  defp event(key, field) do
    %Definition{
      key: key,
      kind: :emit,
      scope: :account,
      version: 1,
      input: %{field => :string},
      delivery: [:live, :durable],
      source: "/support"
    }
  end

  defp prompt_key(scope), do: "support.responder.#{scope}.prompt"

  defp prompt(scope) do
    %Definition{
      key: prompt_key(scope),
      kind: :contribute,
      scope: scope,
      version: 1,
      input: %{"session_id" => :string},
      output: %{"text" => :string}
    }
  end

  @doc "Inserts a chat or ticket, staging its account event inside the caller's transaction."
  @spec insert(Ecto.Changeset.t()) ::
          {:ok, Session.t() | Ticket.t()} | {:error, Ecto.Changeset.t()}
  def insert(changeset) do
    with {:ok, record} <- Repo.insert(changeset) do
      stage_creation(record)
      {:ok, record}
    end
  end

  defp stage_creation(record) do
    {key, _, data} = milestone(record)

    if observed?(record, key) do
      case Hooks.emit(context(record.account_id), key, data) do
        :ok -> :ok
        {:error, _} -> Repo.rollback(:support_event_failed)
      end
    end
  end

  @doc "Retains best-effort visitor tracking for milestones without a shared observer."
  @spec track(Session.t() | Ticket.t()) :: :ok
  def track(record) do
    {key, name, data} = milestone(record)
    unless observed?(record, key), do: VisitorContext.track(name, data, %{})
    :ok
  end

  defp observed?(%{account_id: nil}, _), do: false
  defp observed?(_, key), do: match?({:ok, [_ | _]}, Hooks.handlers(key))

  defp milestone(%Session{id: id}), do: {@chat, "support_chat_started", %{"session_id" => id}}
  defp milestone(%Ticket{id: id}), do: {@ticket, "support_ticket_created", %{"ticket_id" => id}}

  @doc "Joins host-provided prompt sections in dispatch order, or returns nil for the legacy fallback."
  @spec prompt_addendum(Session.t()) :: String.t() | nil
  def prompt_addendum(session) do
    scope = if session.account_id, do: :account, else: :installation
    key = prompt_key(scope)

    with {:ok, [_ | _]} <- Hooks.handlers(key),
         {:ok, sections} <-
           Hooks.contribute(context(session.account_id), key, %{"session_id" => session.id}),
         [_ | _] = text <- for(%{"text" => value} <- sections, value != "", do: value) do
      Enum.join(text, "\n\n")
    else
      _ -> nil
    end
  end

  defp context(nil), do: Context.installation!(nil)
  defp context(id), do: Context.account!(%Scope{account: %Account{id: id}})
end

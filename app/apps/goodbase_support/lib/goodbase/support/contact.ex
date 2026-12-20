defmodule GoodBase.Support.Contact do
  @moduledoc "Accepts idempotent, anonymous contact requests through Support."
  import Ecto.Query
  alias GoodBase.Repo
  alias GoodBase.Support.{Session, Sessions, Ticket, Tickets, VisitorToken}

  @table "support_contact_submissions"

  @doc "Claims a submission and creates its chat and ticket atomically."
  @spec submit(binary(), term(), String.t()) :: :ok | {:error, atom()}
  def submit(key, %{"name" => name, "email" => email, "message" => message}, ip)
      when is_binary(name) and is_binary(email) and is_binary(message) do
    attrs = %{
      requester_name: String.trim(name),
      requester_email: String.trim(email),
      description: String.trim(message),
      subject: "Website contact",
      source: :chat_customer
    }

    if valid?(attrs) do
      persist(key, attrs, ip)
    else
      {:error, :invalid}
    end
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError] -> {:error, :unavailable}
  end

  def submit(_, _, _), do: {:error, :invalid}

  defp persist(key, attrs, ip) do
    digest =
      :crypto.hash(
        :sha256,
        Jason.encode!([attrs.requester_name, attrs.requester_email, attrs.description])
      )

    case Repo.transact(fn -> claim(key, digest, attrs, ip) end) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp valid?(attrs) do
    changeset =
      Ticket.create_changeset(attrs)
      |> Ecto.Changeset.validate_required([:requester_name, :requester_email])
      |> Ecto.Changeset.validate_length(:requester_name, max: 120)

    changeset.valid? and
      not Enum.any?(
        [attrs.requester_name, attrs.requester_email, attrs.description],
        &String.contains?(&1, "\0")
      )
  end

  defp claim(key, digest, attrs, ip) do
    case Repo.insert_all(@table, [%{key: key, digest: digest}], on_conflict: :nothing) do
      {1, _} ->
        deliver(attrs, ip)

      {0, _} ->
        stored = Repo.one!(from s in @table, where: s.key == ^key, select: s.digest)
        if stored == digest, do: {:ok, :replay}, else: {:error, :conflict}
    end
  end

  defp deliver(attrs, ip) do
    caller = %{visitor_token: VisitorToken.generate(), ip: ip}
    visitor = %{visitor_name: attrs.requester_name, visitor_email: attrs.requester_email}

    with {:ok, session} <- Sessions.start_new_session(caller),
         {:ok, session} <- Repo.update(Session.transition_changeset(session, visitor)),
         {:ok, ticket, _} <-
           Tickets.create_ticket_from_chat({:customer, caller}, session.id, attrs) do
      {:ok, ticket}
    else
      {:error, :rate_limited} -> {:error, :rate_limited}
      {:error, _} -> {:error, :unavailable}
    end
  end
end

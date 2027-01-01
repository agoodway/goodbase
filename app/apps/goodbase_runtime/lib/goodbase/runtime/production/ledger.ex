defmodule GoodBase.Runtime.Production.Ledger do
  @moduledoc """
  Closed dispositions for the mandatory local ledger. AUDIT supplies server
  identifiers and database timestamps. A decision here performs no insert.
  """

  alias GoodBase.Runtime.Production.Fields

  @operations [:nodes, :observations, :observation, :incidents, :incident, :operation_examples]
  @denials [:unauthenticated, :forbidden, :invalid_request, :rate_limited, :not_found]
  @failures [
    :policy_unavailable,
    :audit_unavailable,
    :store_unavailable,
    :node_unavailable,
    :deadline,
    :incompatible_version
  ]

  @doc "Builds the entire pre-auth row without accepting request metadata."
  @spec pre_auth(binary(), atom(), DateTime.t() | nil, term()) ::
          {:ok, map()} | {:error, :invalid_attempt}
  def pre_auth(request_id, operation, at, outcome) when operation in @operations do
    with true <- Fields.id?(request_id, "req_") and (is_nil(at) or Fields.utc?(at)),
         {disposition, reason} <- pre_auth_outcome(outcome) do
      row = %{
        request_id: request_id,
        operation: operation,
        disposition: disposition,
        reason: reason
      }

      {:ok, if(at, do: Map.put(row, :at, at), else: row)}
    else
      _ -> {:error, :invalid_attempt}
    end
  end

  def pre_auth(_, _, _, _), do: {:error, :invalid_attempt}

  defp pre_auth_outcome(:attempt), do: {:attempt, nil}
  defp pre_auth_outcome(:interrupted), do: {:interrupted, :interrupted}
  defp pre_auth_outcome(reason) when reason in @denials, do: {:denied, reason}
  defp pre_auth_outcome(reason) when reason in @failures, do: {:failed, reason}
  defp pre_auth_outcome(_), do: :error

  @doc "Only successful reads with both commits may release evidence. Denials stay denied."
  @spec delivery(atom(), term(), term()) :: {:ok, :complete | :partial} | {:error, atom()}
  def delivery(reason, _, _) when reason in @denials, do: {:error, reason}
  def delivery(outcome, :ok, :ok) when outcome in [:complete, :partial], do: {:ok, outcome}

  def delivery(reason, :ok, :ok) when reason in @failures or reason == :interrupted,
    do: {:error, reason}

  def delivery(_, _, _), do: {:error, :audit_unavailable}

  @doc """
  Classifies the result of a single state change and ledger transaction.
  Only a successful joint commit can acknowledge a reservation or publish a seal.
  """
  @spec transition(term(), term()) :: :ok | {:error, :audit_unavailable | :invalid_transition}
  def transition(event, :ok)
      when event in [:policy_activated, :policy_disabled, :reserved, :sealed, :abandoned, :purged],
      do: :ok

  def transition({:attachment, state}, :ok)
      when state in [:off, :unavailable, :pending, :linked, :unmatched, :failed, :removed],
      do: :ok

  def transition(_, :ok), do: {:error, :invalid_transition}
  def transition(_, _), do: {:error, :audit_unavailable}
end

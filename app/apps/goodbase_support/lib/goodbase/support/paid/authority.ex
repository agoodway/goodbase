defmodule GoodBase.Support.Paid.Authority do
  @moduledoc "Session-specific service grant for anonymous replies."
  @behaviour GoodBase.Authorization.Execution
  alias GoodBase.Repo
  alias GoodBase.Spending.Ledger
  alias GoodBase.Support.Paid.Turn
  @permission "support:paid_reply"

  @impl true
  def resolve_execution(ref) do
    with %Turn{user_id: nil, status: "active", ceiling: [@permission], purpose: "support_reply"} =
           row <- Repo.get(Turn, ref),
         true <- DateTime.after?(row.expires_at, Ledger.now()),
         true <- Turn.live?(row) and configured?(row) do
      grant =
        Map.take(row, [
          :account_id,
          :grant_id,
          :generation,
          :ceiling,
          :purpose,
          :constraints,
          :expires_at
        ])

      {:ok,
       Map.merge(grant, %{
         status: :active,
         principal: {:service_account, row.service_account_id, row.service_generation}
       })}
    else
      _ -> {:error, :forbidden}
    end
  end

  defp configured?(row) do
    opts = Application.get_env(:goodbase_support, :responder, [])
    sponsor = opts[:sponsors][row.constraints["account_id"] || :accountless]

    with {:spending, paths} <- opts[:billing],
         true <-
           paths[:service] == row.operation and row.operation == row.constraints["operation"],
         true <- row.session_id == row.constraints["session_id"] do
      sponsor[:account_id] == row.account_id and
        sponsor[:service_account_id] == row.service_account_id and
        sponsor[:generation] == row.service_generation
    else
      _ -> false
    end
  end

  @impl true
  def authorize_resource(
        %{execution: %{ref: ref, grant: grant}, service_account: service, account: account},
        @permission,
        resource,
        constraints
      ) do
    with true <- is_integer(service.daily_usd_cents) and service.daily_usd_cents > 0,
         {:ok, ^grant} <- resolve_execution(ref),
         true <- grant.account_id == account.id and grant.constraints == constraints,
         true <- grant.principal == {:service_account, service.id, service.generation},
         true <-
           is_nil(resource) or
             resource == Repo.get(GoodBase.Support.Session, constraints["session_id"]) do
      :ok
    else
      _ -> {:error, :forbidden}
    end
  end

  def authorize_resource(_, _, _, _), do: {:error, :forbidden}

  @doc "Checks the exact service grant, origin and registered operation."
  def authorize_spending(%{execution: %{ref: origin, grant: grant}} = scope, origin, name, %{
        permission: @permission,
        category: "support"
      }) do
    if grant.constraints["operation"] == name,
      do: authorize_resource(scope, @permission, nil, grant.constraints),
      else: {:error, :forbidden}
  end

  def authorize_spending(_, _, _, _), do: {:error, :forbidden}
end

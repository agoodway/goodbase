defmodule GoodBase.Search.Vectors.Authority do
  @moduledoc "Revalidates a dedicated, account-bound embedding grant at every permission check."
  @behaviour GoodBase.Authorization.Execution
  alias GoodBase.Authorization
  alias GoodBase.Search.Vectors.{Manifest, Model}

  @doc "Finds a dedicated grant for the owner or the configured sponsor."
  def grant(m, owner) do
    opts = Model.configured()[m.id]
    payer = owner || opts[:sponsor]

    with %{
           service_account_id: service,
           generation: generation,
           grant_id: id,
           expires_at: %DateTime{} = expiry
         } <- get_in(opts, [:grants, payer]),
         true <- is_binary(payer) and is_integer(generation) and generation > 0 do
      {:ok,
       %{
         account_id: payer,
         service_account_id: service,
         service_generation: generation,
         grant_id: id,
         generation: generation,
         expires_at: expiry,
         ceiling: ["search:paid_embed"],
         status: "active"
       }}
    else
      _ -> {:error, :spending_denied}
    end
  end

  @doc "Reloads a live service principal and its bound execution."
  def scope(batch),
    do:
      Authorization.load_execution_scope(
        batch.account_id,
        principal(batch),
        {:search_paid, batch.id}
      )

  defp principal(b), do: {:service_account, b.service_account_id, b.service_generation}

  @impl true
  def resolve_execution(ref) do
    with %{id: ^ref, status: "active"} = b <- Manifest.live(ref),
         {:ok, current} <- grant(%{id: b.model_id}, b.constraints["owner"]),
         true <- Map.take(b, Map.keys(current)) == current,
         true <- Manifest.current?(b) do
      {:ok,
       %{
         account_id: b.account_id,
         principal: principal(b),
         grant_id: b.grant_id,
         generation: b.generation,
         ceiling: b.ceiling,
         expires_at: b.expires_at,
         purpose: b.purpose,
         status: :active,
         constraints: b.constraints
       }}
    else
      _ -> {:error, :forbidden}
    end
  end

  @impl true
  def authorize_resource(%{execution: %{ref: ref}} = scope, "search:paid_embed", nil, constraints) do
    with %{constraints: ^constraints} = b <- Manifest.live(ref), do: authorize(scope, b)
  end

  def authorize_resource(_, _, _, _), do: {:error, :forbidden}

  @doc "Checks operation and origin on delegated admission."
  def authorize_spending(scope, origin, name, %{
        permission: "search:paid_embed",
        category: "search"
      }) do
    with %{operation: ^name} = b <- Manifest.live(origin), do: authorize(scope, b)
  end

  def authorize_spending(_, _, _, _), do: {:error, :forbidden}

  @doc "Matches the actor to the persisted payer and generation."
  def authorize(%{account: %{id: account}, user: %{id: user}, service_account: nil}, %{
        account_id: account,
        user_id: user,
        purpose: "query"
      }),
      do: :ok

  def authorize(
        %{
          account: %{id: account},
          execution: %{ref: id, resolver: __MODULE__},
          service_account: %{id: service, generation: gen, daily_usd_cents: cents}
        },
        %{account_id: account, id: id, service_account_id: service, service_generation: gen}
      )
      when is_integer(cents) and cents > 0, do: :ok

  def authorize(_, _), do: {:error, :forbidden}
end

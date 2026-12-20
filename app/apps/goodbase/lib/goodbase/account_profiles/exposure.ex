defmodule GoodBase.AccountProfiles.Exposure do
  @moduledoc "Account restrictions applied in addition to the caller's existing grants."
  alias GoodBase.AccountProfiles.{Catalog, Decision, Operation, Resolver, Store}

  @doc "Unknown operations and failed lookups are closed."
  @spec exposed?(map(), :api | :mcp, String.t()) :: boolean()
  def exposed?(%{account: %{id: account_id}}, surface, id)
      when is_binary(account_id) and surface in [:api, :mcp] and is_binary(id) do
    key = "#{surface}.operation.#{id}"

    with {:ok, %{operation: %Operation{} = op} = d} <- Catalog.fetch(key),
         {:ok, decision} <-
           Resolver.decide(
             d,
             Store.layers(account_id, DateTime.utc_now())
           ) do
      allowed?(decision, op)
    else
      _ -> false
    end
  end

  def exposed?(_, _, _), do: false

  @doc "Translates the winning policy through the operation's declared access rules."
  @spec allowed?(Decision.t(), Operation.t()) :: boolean()
  def allowed?(%Decision{value: "allow"}, _), do: true
  def allowed?(%Decision{value: "read_only"}, %Operation{write: false}), do: true
  def allowed?(_, _), do: false
end

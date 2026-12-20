defmodule GoodBase.AccountProfiles do
  @moduledoc "Account policy decisions, authorized inspections and previewed operator changes."
  alias GoodBase.AccountProfiles.{Commands, Exposure, Queries, Resolver}

  @doc "Resolve one registered key for an account at a UTC instant."
  defdelegate resolve(account_id, key, at), to: Resolver

  @doc "Evaluate an account operation after normal authentication and authorization."
  defdelegate exposed?(scope, surface, operation_id), to: Exposure

  @doc "Calculate the proposed changes and a revision token without persisting them."
  defdelegate preview(scope, command), to: Commands

  @doc "Recheck the operator and preview, then commit and audit the change atomically."
  defdelegate apply_change(scope, command, token), to: Commands

  @doc "Read a page of authorized operator data or account-safe values."
  defdelegate query(scope, query), to: Queries
end

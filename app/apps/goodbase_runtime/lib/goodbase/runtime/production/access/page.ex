defmodule GoodBase.Runtime.Production.Access.Page do
  @moduledoc """
  A superadmin reading one account's examples on an admin page.

  Build it when the page starts a search and reuse it for that search's later
  pages, because a cursor belongs to the exact authority that opened it. It
  lasts one minute, as cursors do.
  """

  alias GoodBase.Accounts.Scope

  @enforce_keys [:scope, :account_id, :opened_at]
  @derive {Inspect, only: [:account_id, :opened_at]}
  defstruct @enforce_keys

  @type t :: %__MODULE__{scope: Scope.t(), account_id: binary(), opened_at: DateTime.t()}

  @doc "Name the account to read. Every read still checks the superadmin again."
  @spec open(Scope.t(), binary()) :: t()
  def open(%Scope{} = scope, account_id),
    do: %__MODULE__{scope: scope, account_id: account_id, opened_at: DateTime.utc_now()}
end

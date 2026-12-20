defmodule GoodBase.Hooks.Context do
  @moduledoc "Trusted operation scope, separate from editable fields. Does not grant authority."
  alias GoodBase.Accounts.Scope
  alias GoodBase.Hooks.Schema

  defstruct [:scope, :account_id, :correlation_id]

  @type t :: %__MODULE__{
          scope: Scope.t() | nil,
          account_id: Ecto.UUID.t() | nil,
          correlation_id: String.t() | nil
        }

  @doc "Pins the selected account."
  @spec account!(Scope.t()) :: t()
  def account!(scope),
    do: build!(:account, scope, get_in(scope, [Access.key(:account), Access.key(:id)]))

  @doc "Requires no selected account or membership."
  @spec installation!(Scope.t() | nil) :: t()
  def installation!(scope), do: build!(:installation, scope, nil)

  defp build!(kind, scope, id) do
    ctx = %__MODULE__{scope: scope, account_id: id}
    if valid?(ctx, kind), do: ctx, else: raise(ArgumentError, "invalid hook context")
  end

  @doc "Revalidates trusted context at the dispatch boundary."
  @spec valid?(term(), atom()) :: boolean()
  def valid?(%__MODULE__{correlation_id: c} = ctx, kind),
    do: (is_nil(c) or (is_binary(c) and String.valid?(c))) and matches?(ctx, kind)

  def valid?(_, _), do: false

  defp matches?(%{scope: %Scope{account: %{id: id}, account_user: m}, account_id: id}, :account),
    do: Schema.uuid?(id) and (is_nil(m) or match?(%{account_id: ^id}, m))

  defp matches?(%{scope: s, account_id: nil}, :installation),
    do: is_nil(s) or match?(%Scope{account: nil, account_user: nil}, s)

  defp matches?(_, _), do: false
end

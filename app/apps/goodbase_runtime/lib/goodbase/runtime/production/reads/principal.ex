defmodule GoodBase.Runtime.Production.Reads.Principal do
  @moduledoc "Refresh an already authenticated directory binding without forwarding credentials."
  alias GoodBase.Runtime.Production.Access.Principal
  alias GoodBase.Runtime.Production.TenantGrant

  @doc """
  Recheck the login, its owner's superadmin status and its approval on the selected boot.

  The access token stays at ingress, so its bound expiry is returned unchanged.
  Page reads never reach another boot.
  """
  @spec resolve(TenantGrant.reader()) ::
          {:ok, TenantGrant.principal()} | :error | {:error, :store_unavailable}
  def resolve(%{
        grant_id: id,
        grant_generation: generation,
        account_id: account,
        user_id: user,
        token_expires_at: %DateTime{} = expires_at
      })
      when is_binary(id) do
    with {:ok, %{id: ^user} = owner, %{generation: ^generation} = proof} <- Principal.login(id) do
      Principal.approved(owner, proof, account, expires_at)
    else
      {:error, :unavailable} -> {:error, :store_unavailable}
      _ -> :error
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :store_unavailable}
  end

  def resolve(_), do: :error
end

defmodule GoodBase.Accounts.AdminAccess do
  @moduledoc "Installation access changes made by a recently authenticated superadmin."
  import Ecto.Query
  alias GoodBase.{Accounts, Audit, Repo}
  alias GoodBase.Accounts.{Scope, User}

  @doc "Changes another user's superadmin status after locking and rechecking both users."
  @spec change(Scope.t(), User.t(), boolean()) :: {:ok, User.t()} | {:error, term()}
  def change(scope, user, enabled) when is_boolean(enabled) do
    Repo.transaction(fn ->
      authorize!(scope, user, enabled)
      apply_change(scope, user, enabled)
    end)
  end

  defp authorize!(scope, user, enabled) do
    unless Scope.superadmin?(scope) and Accounts.sudo_mode?(scope.user) and
             is_nil(scope.admin_api_key) and scope.user.id != user.id do
      Repo.rollback(:unauthorized)
    end

    ids = [scope.user.id, user.id]

    users =
      Repo.all(from u in User, where: u.id in ^ids, order_by: u.id, lock: "FOR UPDATE")
      |> Map.new(&{&1.id, &1})

    unless match?(%User{superadmin: true}, users[scope.user.id]) and
             match?(%User{superadmin: current} when current != enabled, users[user.id]) do
      Repo.rollback(:unauthorized)
    end
  end

  defp apply_change(scope, user, enabled) do
    case Accounts.set_superadmin(user, enabled) do
      {:ok, updated} ->
        Audit.log(
          scope,
          if(enabled, do: "user.superadmin_granted", else: "user.superadmin_revoked"),
          {"user", user.id}
        )

        updated

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end
end

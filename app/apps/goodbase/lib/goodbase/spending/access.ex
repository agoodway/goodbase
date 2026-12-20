defmodule GoodBase.Spending.Access do
  @moduledoc false
  import Ecto.Query
  alias GoodBase.Accounts.{Account, Scope, User}
  alias GoodBase.{Audit, Authorization, Repo}
  alias GoodBase.Spending.{Control, Ledger, Price, Window}

  @doc "Whether the scope may never spend. A service account's own credential may not."
  def refused?(scope), do: not is_nil(Map.get(scope || %{}, :service_credential))

  @doc "Rebuilds a delegated scope under the same permission lock as the ledger mutation."
  def execute(%Scope{service_credential: credential}, _, _) when not is_nil(credential),
    do: {:error, :forbidden}

  def execute(%Scope{execution: %{key: key, ref: ref} = binding} = scope, permission, fun) do
    Authorization.permission_transaction(scope, permission, fn _ ->
      with {:ok, %Scope{execution: ^binding} = fresh} <-
             Authorization.load_execution_scope(
               scope.account.id,
               Scope.principal(scope),
               {key, ref}
             ) do
        fun.(fresh)
      else
        _ -> {:error, :forbidden}
      end
    end)
  end

  def execute(scope, permission, fun), do: member(scope, permission, fun)

  @doc "Reloads active membership under the account permission lock."
  def member(
        %Scope{
          user: %User{},
          account: %Account{id: id},
          service_credential: nil,
          impersonator: nil,
          admin_api_key: nil
        } = scope,
        permission,
        fun
      ) do
    Authorization.permission_transaction(scope, permission, fn resolved ->
      human!(scope)

      with %Account{status: :active} = account <- Repo.get(Account, id),
           {:ok, fresh} <- Authorization.load_scope(scope, account),
           true <- fresh.account_user.id == resolved.account_user.id do
        fun.(fresh)
      else
        _ -> {:error, :forbidden}
      end
    end)
  end

  def member(_, _, _), do: {:error, :forbidden}

  @doc "Locks and checks the current installation administrator."
  def admin(
        %Scope{
          user: %User{id: id},
          impersonator: nil,
          admin_api_key: nil
        } = scope,
        fun
      ) do
    Repo.transact(fn ->
      human!(scope)

      if Repo.one(from u in User, where: u.id == ^id, select: u.superadmin, lock: "FOR SHARE"),
        do: fun.(),
        else: {:error, :forbidden}
    end)
  end

  def admin(_, _), do: {:error, :forbidden}

  defp human!(scope) do
    if Map.get(scope, :execution) || Map.get(scope, :service_account),
      do: Repo.rollback(:forbidden)
  end

  @doc "Compares the expected control revision before an audited update."
  def edit(actor, target, expected, change, reason) do
    cond do
      !valid_target?(target) or !label?(reason) ->
        {:error, :invalid}

      Scope.superadmin?(actor) ->
        admin(actor, fn -> write(actor, target, expected, change, reason, true) end)

      match?(%Scope{account: %Account{}}, actor) and target == "account/" <> actor.account.id ->
        member(actor, "spending:manage", fn fresh ->
          write(fresh, target, expected, change, reason, false)
        end)

      true ->
        {:error, :forbidden}
    end
  end

  @doc """
  Runs `fun` when the actor may read a control: an installation administrator
  for any target, or a member with `spending:view` for a target in their account.
  """
  def view(actor, target, fun) do
    cond do
      !valid_target?(target) -> {:error, :invalid}
      Scope.superadmin?(actor) -> admin(actor, fun)
      own_target?(actor, target) -> member(actor, "spending:view", fn _ -> fun.() end)
      true -> {:error, :forbidden}
    end
  end

  defp own_target?(%Scope{account: %Account{id: id}}, target) do
    case String.split(target, "/") do
      ["account", ^id] -> true
      [kind, ^id, _] when kind in ["rule", "operation"] -> true
      _ -> false
    end
  end

  defp own_target?(_, _), do: false

  defp write(actor, target, expected, change, reason, admin?) do
    Ledger.lock()
    old = Repo.get(Control, target) || %Control{target: target, limits: %{}}
    if old.revision != expected, do: Repo.rollback(:stale)

    validate_change(change, old, admin?)
    next = save(old, change, %{actor: actor.user.id, reason: reason})

    Audit.log(actor, "spending.control", {"spending", target},
      metadata: %{"reason" => reason, "revision" => next.revision}
    )

    {:ok, next.revision}
  end

  defp validate_change(change, old, admin?) do
    case change do
      %{limits: limits} ->
        validate_limits(limits, Map.get(change, :window, old.window), old, admin?)

      %{paused: false} when not admin? ->
        Repo.rollback(:forbidden)

      %{paused: value} when is_boolean(value) ->
        :ok

      _ ->
        Repo.rollback(:invalid)
    end
  end

  defp validate_limits(limits, window, old, admin?) do
    unless Price.limits?(limits) and Window.valid?(window), do: Repo.rollback(:invalid)

    # A new window starts counting from zero, so only an administrator may switch.
    unless admin? or (window == old.window and old.limits != %{} and tighter?(limits, old.limits)),
      do: Repo.rollback(:forbidden)
  end

  defp tighter?(limits, prior),
    do: Enum.all?(prior, fn {k, v} -> Map.has_key?(limits, k) and limits[k] <= v end)

  @doc "Persists the next control revision and event under the ledger lock."
  def save(old, change, metadata) do
    next = struct!(old, Map.put(change, :revision, old.revision + 1))

    next =
      if next.window == old.window, do: next, else: %{next | window_generation: next.revision}

    Repo.insert!(next,
      on_conflict: {:replace, [:revision, :limits, :window, :window_generation, :paused]},
      conflict_target: [:target]
    )

    Ledger.journal(
      next.target,
      next.revision,
      "control",
      Map.merge(metadata, %{limits: next.limits, window: next.window, paused: next.paused})
    )

    Ledger.alert("control/#{next.target}/#{next.revision}")
    next
  end

  @doc "Accepts bounded opaque identifiers for audit and pricing."
  def label?(s), do: is_binary(s) and Regex.match?(~r/\A[a-zA-Z0-9_.:-]{1,100}\z/, s)
  defp valid_target?("installation"), do: true

  defp valid_target?(s) when is_binary(s) do
    case String.split(s, "/") do
      [kind, id] when kind in ["provider", "principal", "account", "sku"] -> label?(id)
      [kind, account, id] when kind in ["rule", "operation"] -> label?(account) and label?(id)
      _ -> false
    end
  end

  defp valid_target?(_), do: false
end

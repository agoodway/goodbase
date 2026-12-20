defmodule GoodBase.Spending.Gate do
  @moduledoc false
  alias GoodBase.Repo

  alias GoodBase.Spending.{
    Access,
    Call,
    Control,
    Execution,
    Financial,
    Ledger,
    Operation,
    Price,
    Settlement,
    Window
  }

  @default_enabled Mix.env() == :test

  @doc "Looks up a server-owned operation only while paid dispatch is enabled."
  def operation(name) do
    opts = Application.get_env(:goodbase, GoodBase.Spending, [])

    if Keyword.get(opts, :enabled, @default_enabled) == true,
      do: Map.get(Keyword.get(opts, :operations, %{}), name)
  end

  @doc "Retains lookup access during a dispatch stop."
  def registered(name) do
    Application.get_env(:goodbase, GoodBase.Spending, [])
    |> Keyword.get(:operations, %{})
    |> Map.get(name)
  end

  @doc "Binds a unique operation origin to its first authorized owner."
  def open(scope, name, origin, authority) do
    with_operation(scope, name, fn fresh, op ->
      unless op[:authority] == authority, do: Repo.rollback(:forbidden)
      unless match?({:ok, ^origin}, Ecto.UUID.cast(origin)), do: Repo.rollback(:invalid)
      authorize(op, fresh, origin, name)
      snapshot = Financial.read(fresh, op) |> Financial.snapshot()
      controls = controls(fresh, name, op)
      binding = binding(fresh, op)

      existing =
        Repo.get_by(Execution, account_id: fresh.account.id, operation: name, origin: origin)

      case existing do
        nil ->
          exec =
            struct!(Execution, owner(fresh))
            |> Ecto.Changeset.change(
              operation: name,
              origin: origin,
              binding: binding,
              category: op.category,
              ceilings: Map.merge(ceilings(controls, op), snapshot.targets)
            )
            |> Repo.insert!()

          {:ok, exec.id}

        %{binding: ^binding, id: id, category: category} when category == op.category ->
          {:ok, id}

        _ ->
          {:error, :conflict}
      end
    end)
  end

  @doc "Resolves replays before acquiring exposure against all limits."
  def reserve(scope, id, effect, request) do
    execution(scope, id, fn exec, op, fresh, context ->
      key = hash(op, effect)
      digest = hash(op, {exec.binding, key, request})

      case Repo.get_by(Call, execution_id: id, effect: key) do
        nil -> create(exec, op, fresh, key, digest, request, context)
        %{digest: ^digest} = call -> {:ok, {:existing, Ledger.receipt(call)}}
        _ -> {:error, :conflict}
      end
    end)
  end

  defp create(exec, op, fresh, key, digest, request, {now, _, _} = context) do
    controls = controls(fresh, exec.operation, op)
    snapshot = Financial.snapshot(context)
    period = DateTime.to_date(now)
    financial = Financial.quote(snapshot, exec, period)
    limits = Map.merge(limits(exec, controls, op, period), financial["financial_limits"])

    with {:ok, bound} <- op.adapter.bound(request, op.policy),
         {:ok, maximum} <- Price.charge(op.lines, bound),
         true <- within?(bound, op.maximum) and maximum["money"] <= op.price_ceiling do
      quote = %{
        "lines" => op.lines,
        "maximum" => maximum,
        "sku" => op.sku,
        "project" => op.project,
        "provider" => op.provider,
        "version" => op.version,
        "revisions" => revisions(controls),
        "financial" => financial,
        "financial_limits" => financial["financial_limits"]
      }

      call = %Call{
        execution_id: exec.id,
        effect: key,
        category: op.category,
        profile_id: snapshot.profile_id,
        digest: digest,
        period: period,
        state: "reserved",
        quote: quote,
        allocations: Enum.sort(Map.keys(limits)),
        units: maximum,
        inserted_at: now,
        due_at: DateTime.add(now, 60)
      }

      {:ok, {:reserved, Ledger.reserve(call, limits)}}
    else
      _ -> {:error, :unpriced}
    end
  end

  @doc "Revalidates the reservation and commits the sole send claim."
  def claim(scope, reserved, request) do
    execution(scope, reserved.execution_id, fn exec, op, fresh, context ->
      call = Settlement.fetch(reserved.id)
      controls = controls(fresh, exec.operation, op)
      {now, _, _} = context
      snapshot = Financial.snapshot(context)
      financial = Financial.quote(snapshot, exec, call.period)
      limits = Map.merge(limits(exec, controls, op, call.period), financial["financial_limits"])

      validate_allocations!(call, exec, snapshot, financial, limits)

      unless claimable?(call, now) and
               revisions(controls) == call.quote["revisions"] and op.lines == call.quote["lines"] and
               op.version == call.quote["version"] and
               call.digest == hash(op, {exec.binding, call.effect, request}) and
               call.quote["maximum"]["money"] <= op.price_ceiling and
               within?(Map.drop(call.quote["maximum"], ["money", "calls"]), op.maximum),
             do: Repo.rollback(:stale)

      Ledger.check(call, limits)
      sending = Ledger.transition(call, "sending", %{due_at: DateTime.add(now, op.timeout + 60)})
      {:ok, {sending, op}}
    end)
  end

  defp validate_allocations!(call, exec, snapshot, financial, limits) do
    unless call.category == exec.category and call.profile_id == snapshot.profile_id and
             call.execution_id == exec.id and financial == call.quote["financial"] and
             financial["financial_limits"] == call.quote["financial_limits"] and
             call.allocations == Enum.sort(Map.keys(limits)),
           do: Repo.rollback(:stale)
  end

  defp claimable?(call, now),
    do:
      call.state == "reserved" and DateTime.before?(now, call.due_at) and
        DateTime.to_date(now) == call.period

  defp execution(scope, id, fun) do
    with %Execution{} = exec <- Repo.get(Execution, id) do
      with_operation(scope, exec.operation, fn fresh, op ->
        verify_owner(exec, fresh, op)
        authorize(op, fresh, exec.origin, exec.operation)
        fun.(exec, op, fresh, Financial.read(fresh, op))
      end)
    else
      _ -> {:error, :not_found}
    end
  end

  defp binding(fresh, op) do
    {principal, generation_or_membership} =
      if fresh.service_account,
        do: {fresh.service_account.id, fresh.service_account.generation},
        else: {fresh.user.id, fresh.account_user.id}

    base =
      {principal, generation_or_membership, op.provider, op.project, op.sku, op.rule, op.policy,
       op.permission, op.adapter}

    case {fresh.execution, op[:authority]} do
      {nil, nil} -> hash(op, base)
      {execution, authority} -> hash(op, {base, execution, authority})
    end
  end

  defp owner(scope) do
    %{
      account_id: scope.account.id,
      user_id: scope.user && scope.user.id,
      membership_id: scope.account_user && scope.account_user.id,
      service_account_id: scope.service_account && scope.service_account.id,
      service_generation: scope.service_account && scope.service_account.generation
    }
  end

  defp verify_owner(exec, fresh, op) do
    expected = owner(fresh)
    unless Map.take(exec, Map.keys(expected)) == expected, do: Repo.rollback(:not_found)

    unless exec.category == op.category and exec.binding == binding(fresh, op),
      do: Repo.rollback(:conflict)
  end

  defp with_operation(scope, name, fun) do
    if Access.refused?(scope), do: {:error, :forbidden}, else: run(scope, name, fun)
  end

  defp run(scope, name, fun) do
    case operation(name) do
      nil ->
        {:error, :paused}

      %{permission: permission} = op when is_binary(permission) ->
        Access.execute(scope, permission, &normalize(&1, name, op, fun))

      _ ->
        {:error, :unpriced}
    end
  end

  defp normalize(fresh, name, op, fun) do
    with {:ok, normalized} <- Operation.normalize(name, op), do: fun.(fresh, normalized)
  end

  defp authorize(op, fresh, origin, name) do
    if fresh.execution && is_nil(op[:authority]), do: Repo.rollback(:forbidden)

    if authority = op[:authority] do
      unless authority.authorize_spending(fresh, origin, name, op) == :ok,
        do: Repo.rollback(:forbidden)
    end

    unless op.adapter.authorize(fresh, origin) == :ok, do: Repo.rollback(:forbidden)
  end

  defp controls(scope, name, op) do
    account = scope.account.id

    keys = [
      "installation",
      "account/" <> account,
      "principal/" <> (scope.service_account || scope.user).id,
      "operation/" <> account <> "/" <> name,
      "provider/" <> op.provider,
      "sku/" <> op.sku
    ]

    targets = if op.rule, do: ["rule/" <> account <> "/" <> op.rule | keys], else: keys
    service_ceiling(Ledger.controls(targets), scope.service_account)
  end

  @nanodollars_per_cent 10_000_000
  defp service_ceiling(controls, %{id: id, daily_usd_cents: cents}) do
    limits =
      case cents do
        nil -> %{}
        0 -> %{"money" => 0, "calls" => 0}
        amount -> %{"money" => amount * @nanodollars_per_cent}
      end

    target = "service/" <> id
    Map.put(controls, target, %Control{target: target, limits: limits, revision: cents || -1})
  end

  defp service_ceiling(controls, _), do: controls

  defp revisions(cs), do: Map.new(cs, fn {k, c} -> {k, c.revision} end)

  defp ceilings(cs, op),
    do: Map.put(Map.new(cs, fn {k, c} -> {k, c.limits} end), "lifetime", op.lifetime)

  defp limits(exec, cs, op, day) do
    Map.new(ceilings(cs, op), fn {key, current} ->
      bucket =
        if key == "lifetime",
          do: "lifetime/" <> exec.id,
          else: Window.bucket(cs[key], day)

      # A control added after open, such as a new service cap, has no pinned ceiling.
      pinned = Map.get(exec.ceilings, key, current)
      {bucket, Map.merge(pinned, current, fn _, a, b -> min(a, b) end)}
    end)
  end

  defp within?(bound, maxima),
    do: Enum.all?(bound, fn {k, v} -> Map.has_key?(maxima, k) and v <= maxima[k] end)

  defp hash(op, value),
    do: :crypto.mac(:hmac, :sha256, op.secret, :erlang.term_to_binary(value, [:deterministic]))
end

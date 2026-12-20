defmodule GoodBase.CDC.Triggers do
  @moduledoc "Commit-ordered workflow consent and durable trigger routing."
  @behaviour GoodBase.CDC.Destination
  import GoodBase.CDC
  alias GoodBase.Accounts.{Account, AccountUser, Scope, User}
  alias GoodBase.{Audit, Authorization, Repo}
  alias GoodBase.CDC.Triggers.{Evidence, Rules, Service}

  @impl true
  def recovery, do: :manual
  @impl true
  def validate!(_, %{"fields" => _} = route) when map_size(route) == 1, do: :ok
  @impl true
  def deliver(_, _), do: {:reject, :capture_only}

  @doc "Creates a new pending generation and its publication marker together."
  def grant(scope, name, {:membership, _} = principal) when is_binary(name),
    do: create_grant(scope, name, principal)

  def grant(scope, name, {:service_account, _, _} = principal) when is_binary(name),
    do: create_grant(scope, name, principal)

  def grant(_, _, _), do: {:error, :unsupported}

  defp create_grant(scope, name, principal) do
    stream = config()[:stream]

    human(scope, "cdc:manage", fn account ->
      with r when is_list(r) <- Rules.rules()[name],
           true <- Rules.settings()[:enabled] == true,
           {:ok, _} <- Authorization.authorize(scope, r[:permission]),
           {:ok, binding} <- delegate(scope, principal, r),
           [[grant]] <-
             query(
               """
               INSERT INTO cdc_trigger_grants(stream,account_id,rule,version,membership,executor,grantor,service_account_id,service_generation,gap)
               SELECT $1,$2::text::uuid,$3,$4,$5::text::uuid,$6::text::uuid,$7::text::uuid,$9::text::uuid,$10,
                 (SELECT coalesce(max(id),0) FROM cdc_gaps WHERE stream=$1)
               FROM cdc_trigger_versions WHERE rule=$3 AND version=$4 AND digest=$8
               AND NOT EXISTS(SELECT FROM cdc_gaps WHERE stream=$1 AND closed_at IS NULL)
               ON CONFLICT DO NOTHING RETURNING id::text
               """,
               [
                 stream,
                 account,
                 name,
                 r[:version],
                 binding.member,
                 binding.user,
                 scope.user.id,
                 Rules.fingerprint(r),
                 binding.service,
                 binding.generation
               ]
             ).rows do
        query("INSERT INTO cdc_trigger_markers VALUES ($1::text::uuid,$2::text::uuid)", [
          account,
          grant
        ])

        audit(scope, "grant", grant)
      else
        _ -> {:error, :not_allowed}
      end
    end)
  end

  defp delegate(scope, {:membership, id}, r) do
    with true <- Ecto.UUID.cast(id) == {:ok, id},
         {:ok, delegate} <- resolve(scope.account.id, id, nil, r[:permission]) do
      {:ok, %{member: id, user: delegate.user.id, service: nil, generation: nil}}
    end
  end

  defp delegate(scope, {:service_account, id, generation}, r) do
    with true <- Service.enabled?(r),
         {:ok, _} <- Authorization.authorize(scope, "service_accounts:delegate"),
         {:ok, %{generation: ^generation, effective_permissions: permissions}} <-
           GoodBase.ServiceAccounts.fetch(scope, id),
         true <- r[:permission] in permissions do
      {:ok, %{member: nil, user: nil, service: id, generation: generation}}
    else
      _ -> {:error, :denied}
    end
  end

  @doc "Revokes a generation, including markers still in the WAL backlog."
  def revoke(scope, id) do
    human(scope, "cdc:manage", fn account ->
      case query(
             "UPDATE cdc_trigger_grants SET revoked_at=now() WHERE id=$1::text::uuid AND account_id=$2::text::uuid AND revoked_at IS NULL",
             [id, account]
           ).num_rows do
        1 ->
          query(
            "UPDATE cdc_trigger_intents SET state='cancelled',input=NULL WHERE grant_id=$1::text::uuid AND state IN ('pending','dead')",
            [id]
          )

          audit(scope, "revoke", id)

        0 ->
          {:error, :not_found}
      end
    end)
  end

  @doc "Checks a current interactive membership under the account lock."
  def human(
        %Scope{
          impersonator: nil,
          admin_api_key: nil,
          account_user: %{id: member},
          account: %{id: account}
        } = scope,
        perm,
        fun
      ) do
    if Map.get(scope, :service_account) || Map.get(scope, :execution) do
      {:error, :unauthorized}
    else
      Authorization.permission_transaction(scope, perm, fn
        %{account_user: %{id: ^member}} -> fun.(account)
        _ -> {:error, :unauthorized}
      end)
    end
  end

  def human(_, _, _), do: {:error, :unauthorized}

  @doc "Records an authorized trigger operation."
  def audit(scope, "resume" = action, id) do
    :ok = Audit.log(scope, "cdc.trigger." <> action, {"cdc_trigger", id})
    {:ok, id}
  end

  def audit(scope, action, id) do
    :ok = Evidence.management(scope, action, id)
    {:ok, id}
  end

  @doc "Rebuilds current delegated authority without falling back to the grantor."
  def resolve(account, member, user, permission) do
    with %Account{status: :active} = a <- Repo.get(Account, account),
         %AccountUser{user_id: uid, locked_at: nil} <-
           Repo.get_by(AccountUser, id: member, account_id: account),
         true <- is_nil(user) or uid == user,
         %User{} = u <- Repo.get(User, uid),
         {:ok, %{account_user: %{id: ^member}} = scope} <-
           Authorization.load_scope(Scope.for_user(u), a),
         {:ok, _} <- Authorization.authorize(scope, permission) do
      {:ok, scope}
    else
      _ -> {:error, :denied}
    end
  end

  @doc false
  def executor(%{"service_account_id" => id} = row, r, ref) when is_binary(id) do
    Service.load(
      row["account_id"],
      {:service_account, id, row["service_generation"]},
      ref,
      r[:permission]
    )
  end

  def executor(row, r, _) do
    resolve(row["account_id"], row["membership"], row["executor"], r[:permission])
  end

  @doc "Records a trigger decision inside the receipt transaction."
  def capture(c, route, data, old) do
    true = Repo.in_transaction?()

    if c.table == Rules.marker() do
      query(
        """
        UPDATE cdc_trigger_grants g SET boundary=$1::text::pg_lsn
        WHERE id=$2::text::uuid AND account_id=$3::text::uuid AND stream=$4 AND revoked_at IS NULL AND boundary IS NULL
          AND (g.service_account_id IS NULL OR EXISTS(
            SELECT FROM service_accounts s WHERE s.id=g.service_account_id AND s.account_id=g.account_id
            AND s.status='active' AND s.generation=g.service_generation))
        """,
        [c.lsn, data["id"], c.account_id, c.stream]
      )

      0
    else
      decide(c, Map.take(data, route[:fields]), Map.take(old, route[:fields]))
    end
  end

  defp decide(c, data, old) do
    grants =
      query(
        """
        SELECT g.rule,g.id::text,g.version,v.digest,g.service_account_id IS NOT NULL FROM cdc_trigger_grants g JOIN cdc_trigger_versions v USING(rule,version)
        WHERE stream=$1 AND account_id=$2::text::uuid AND revoked_at IS NULL AND boundary<$3::text::pg_lsn
          AND (g.service_account_id IS NULL OR EXISTS(
            SELECT FROM service_accounts s WHERE s.id=g.service_account_id AND s.account_id=g.account_id
            AND s.status='active' AND s.generation=g.service_generation))
          AND gap=(SELECT coalesce(max(id),0) FROM cdc_gaps WHERE stream=$1)
        FOR SHARE OF g
        """,
        [c.stream, c.account_id, c.lsn]
      ).rows
      |> Map.new(fn [name | rest] -> {name, rest} end)

    results =
      for {name, r} <- Rules.rules(),
          r[:table] == c.table,
          c.operation in r[:operations],
          into: %{} do
        result =
          with [id, version, hash, service?] <- grants[name],
               true <- not service? or Service.enabled?(r),
               true <- version == r[:version] and hash == Rules.fingerprint(r),
               {:match, input} <- Rules.project(r, data, old) do
            {id, r, input}
          else
            v when v in [:skip, :invalid, :unavailable] -> v
            _ -> :denied
          end

        {name, result}
      end

    matches = for {name, {id, r, input}} <- results, do: {name, id, r, input}
    status = status(c, length(matches))
    summary = Map.new(results, fn {k, v} -> {k, if(is_tuple(v), do: status, else: v)} end)

    for {name, reason} <- summary,
        do: signal(:trigger_decision, %{count: 1}, %{rule: name, reason: reason})

    [[parent]] =
      query(
        """
        INSERT INTO cdc_trigger_decisions(stream,lsn,ordinal,account_id,result)
        VALUES ($1,$2::text::pg_lsn,$3,$4::text::uuid,$5) RETURNING id
        """,
        [c.stream, c.lsn, c.change_index, c.account_id, summary]
      ).rows

    for {name, id, r, input} <- matches, status == :pending, reduce: 0 do
      bytes ->
        key = if r[:serialize_by], do: digest(input[r[:serialize_by]])

        query(
          """
          INSERT INTO cdc_trigger_intents(decision,grant_id,account_id,rule,version,input,serial,occurred_at)
          VALUES ($1,$2::text::uuid,$3::text::uuid,$4,$5,$6,$7,$8)
          """,
          [parent, id, c.account_id, name, r[:version], input, key, c.occurred_at]
        )

        bytes + byte_size(Jason.encode!(input))
    end
  end

  defp status(c, n) do
    limits = Rules.limits()

    cond do
      n > limits[:matches_per_change] ->
        :fanout

      Rules.settings()[:mode] != :live ->
        :observed

      n == 0 ->
        :empty

      true ->
        query("SELECT pg_advisory_xact_lock(hashtext('cdc_trigger_capture'))")

        [[count]] =
          query(
            "SELECT count(*) FROM cdc_trigger_intents WHERE account_id=$1::text::uuid AND state='pending'",
            [c.account_id]
          ).rows

        if count + n > limits[:backlog], do: :overflow, else: :pending
    end
  end
end

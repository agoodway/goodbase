defmodule GoodBase.Oauth.GrantLifecycle do
  @moduledoc """
  Primary-database authority for human API credentials. Writers lock the
  consent revision before any grant or credential. A proof is a snapshot,
  never a bearer credential.
  """
  use Ecto.Schema
  import Ecto.Query
  alias Boruta.Ecto.{Client, TokenStore}
  alias GoodBase.Accounts.{Scope, User}
  alias GoodBase.{Audit, Oauth, Repo}
  alias GoodBase.Oauth.{Consent, TokenResource}

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "oauth_api_grants" do
    field :user_id, :binary_id
    field :client_id, :binary_id
    field :resource, :string
    field :generation, :integer, default: 1
    field :scopes, {:array, :string}
    field :revoked_at, :utc_datetime_usec
    field :reason, :string
    timestamps(type: :utc_datetime_usec)
  end

  @doc "Serializes even the first grant, returning the current consent revision."
  def lock_revision(user, client, advance \\ false) do
    true = Repo.in_transaction?()
    Repo.query!("SET LOCAL lock_timeout = '5s'")

    %{rows: [[revision]]} =
      Repo.query!(
        """
        INSERT INTO oauth_api_revisions AS r (user_id,client_id,resource,revision)
        VALUES ($1,$2,$3,1+$4::bigint)
        ON CONFLICT (user_id,client_id,resource) DO UPDATE SET revision=r.revision+$4
        RETURNING revision
        """,
        [
          Ecto.UUID.dump!(user),
          Ecto.UUID.dump!(client),
          Oauth.api_url(),
          if(advance, do: 1, else: 0)
        ]
      )

    {user, client, revision}
  end

  @doc "Locks the owner before consent or issuance so deletion cannot miss a new family."
  def lock_owner(id) do
    Repo.query!("SET LOCAL lock_timeout = '5s'")

    Repo.one(from u in User, where: u.id == ^id and not is_nil(u.confirmed_at), lock: "FOR SHARE") ||
      Repo.rollback(:invalid_grant)
  end

  @doc "Withdraws API grants inside the account deletion transaction."
  def withdraw_owner(user) do
    clients =
      Repo.all(
        from t in TokenResource,
          where: t.sub == ^user.id and t.resource == ^Oauth.api_url(),
          distinct: true,
          select: t.client_id,
          order_by: t.client_id
      )

    Enum.each(clients, fn client -> {:ok, _} = reduce(Scope.for_user(user), client, []) end)
    :ok
  end

  @doc "Stores consent only if the pending revision still matches."
  def remember(user, client, scopes, basis, revision) do
    Repo.transaction(fn ->
      lock_owner(user.id)
      if lock_revision(user.id, client) != revision, do: Repo.rollback(:stale)
      Consent.grant!(user, client, scopes, Oauth.api_url(), basis)
    end)
  end

  @doc "Binds a new family to the code issued in this transaction."
  def issue_code(user, client, scopes, code) do
    grant =
      Repo.insert!(%__MODULE__{
        user_id: user,
        client_id: client,
        resource: Oauth.api_url(),
        scopes: Enum.sort(Enum.uniq(scopes))
      })

    stamp(grant, code, "code")
  end

  defp stamp(g, value, type) do
    with %TokenResource{} = row <- TokenResource.get_by_value(value),
         true <- row.type == type and row.sub == g.user_id and row.client_id == g.client_id,
         true <- canonical(row.scope) == g.scopes,
         %Client{} = client <- Repo.get(Client, g.client_id),
         true <- "authorization_code" in client.supported_grant_types do
      deadline =
        if row.refresh_token, do: DateTime.to_unix(row.inserted_at) + client.refresh_token_ttl

      query =
        from t in TokenResource,
          where: t.id == ^row.id and is_nil(t.resource) and is_nil(t.api_grant_id)

      {1, _} =
        Repo.update_all(query,
          set: [
            resource: g.resource,
            api_grant_id: g.id,
            api_grant_generation: g.generation,
            api_refresh_deadline: deadline
          ]
        )

      :ok
    else
      _ -> Repo.rollback(:invalid_grant)
    end
  end

  defp canonical(scope) do
    case Oauth.granted_scopes(scope, :api) do
      {:ok, names} -> Enum.sort(names)
      _ -> []
    end
  end

  defp lifetime(kind) do
    now = dynamic(fragment("EXTRACT(EPOCH FROM clock_timestamp())"))
    access = dynamic([t], t.expires_at > ^now)

    refresh =
      dynamic(
        [t, g, c],
        t.refresh_token != "" and
          is_nil(t.refresh_token_revoked_at) and
          "refresh_token" in c.supported_grant_types and t.api_refresh_deadline > ^now and
          fragment(
            "floor(extract(epoch from (? AT TIME ZONE 'UTC'))) + ?",
            t.inserted_at,
            c.refresh_token_ttl
          ) > ^now
      )

    case kind do
      :refresh -> refresh
      :socket -> dynamic(^access or ^refresh)
      _ -> access
    end
  end

  defp current(kind) do
    valid = lifetime(kind)
    type = if kind == :code, do: "code", else: "access_token"

    from t in TokenResource,
      join: g in __MODULE__,
      on: g.id == t.api_grant_id and g.generation == t.api_grant_generation,
      join: c in Client,
      on: c.id == g.client_id,
      join: u in User,
      on: u.id == g.user_id,
      where: not is_nil(u.confirmed_at),
      where: "authorization_code" in c.supported_grant_types,
      where: t.type == ^type,
      where: is_nil(t.revoked_at) and is_nil(g.revoked_at),
      where:
        t.client_id == g.client_id and t.sub == type(g.user_id, :string) and
          t.resource == g.resource and g.resource == ^Oauth.api_url(),
      where: ^valid,
      select: {t, g, u}
  end

  @doc "Live bound access pairs for the connected-apps display."
  def live_pairs(user_id) do
    from t in exclude(current(:socket), :select), where: t.sub == ^user_id
  end

  defp proof(g) do
    Map.put(Map.take(g, [:generation, :user_id, :client_id, :resource, :scopes]), :grant_id, g.id)
  end

  @doc "Validates the exact access row even when Boruta served a cached token."
  def authenticate_access(raw, token) do
    with true <- Oauth.enabled?(),
         {row, g, _} <- Repo.one(from t in current(:access), where: t.value == ^raw),
         true <-
           token.sub == row.sub and token.client.id == row.client_id and
             token.expires_at == row.expires_at,
         true <- canonical(token.scope) == g.scopes and canonical(row.scope) == g.scopes do
      {:ok, proof(g)}
    else
      _ -> {:error, :invalid_credential}
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :unavailable}
  end

  @doc "Returns the validated response with the credential deadline, or nil."
  def introspect(raw, response) do
    kind = if TokenResource.get_by_value(raw), do: :access, else: :refresh

    lookup =
      if kind == :access,
        do: dynamic([t], t.value == ^raw),
        else: dynamic([t], t.refresh_token == ^raw)

    with true <- Oauth.enabled?(),
         {row, g, _, ttl} <-
           Repo.one(
             from [t, g, c, u] in exclude(current(kind), :select),
               where: ^lookup,
               select: {t, g, u, c.refresh_token_ttl}
           ),
         true <- response.sub == g.user_id and response.client_id == g.client_id,
         true <- canonical(response.scope) == g.scopes and canonical(row.scope) == g.scopes,
         true <- response.exp == row.expires_at do
      if kind == :refresh,
        do: %{
          response
          | exp: min(row.api_refresh_deadline, DateTime.to_unix(row.inserted_at) + ttl)
        },
        else: response
    else
      _ -> nil
    end
  end

  @doc "Rechecks the signed generation against a live access or refresh credential."
  def verify(%{grant_id: id, generation: n} = snapshot, required)
      when is_binary(id) and is_integer(n) and n > 0 and n <= 9_223_372_036_854_775_807 do
    with true <- Oauth.enabled?(),
         {:ok, ^id} <- Ecto.UUID.cast(id),
         {row, g, user} <-
           Repo.one(
             from t in current(:socket),
               where: t.api_grant_id == ^id and t.api_grant_generation == ^n,
               limit: 1
           ),
         true <- proof(g) == snapshot and canonical(row.scope) == g.scopes do
      if Enum.all?(required, &(&1 in g.scopes)),
        do: {:ok, user},
        else: {:error, :insufficient_scope}
    else
      _ -> {:error, :invalid_credential}
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :unavailable}
  end

  def verify(_, _), do: {:error, :invalid_credential}

  defp claim(%TokenResource{api_grant_id: id} = row, kind) when is_binary(id) do
    lock_revision(row.sub, row.client_id)
    Repo.one(from g in __MODULE__, where: g.id == ^id, lock: "FOR UPDATE")
    Repo.one(from t in TokenResource, where: t.id == ^row.id, lock: "FOR UPDATE")

    with {fresh, g, user} <- Repo.one(from t in current(kind), where: t.id == ^row.id),
         true <-
           fresh.value == row.value and fresh.refresh_token == row.refresh_token and
             canonical(fresh.scope) == g.scopes do
      {g, user}
    else
      _ -> nil
    end
  end

  defp claim(_, _), do: nil

  @doc "Runs Boruta under the family lock and binds the successor before commit."
  def exchange(row, kind, requested, issue, replay?) do
    transaction(fn ->
      case claim(row, kind) do
        nil when kind == :code ->
          retire_replay(row, replay?)
          :replay

        nil ->
          Repo.rollback(:invalid_grant)

        {g, user} ->
          rotate(g, user, kind, requested, issue)
      end
    end)
  end

  defp retire_replay(%{api_grant_id: id} = row, replay?) when is_binary(id) do
    with %Boruta.Ecto.Token{type: "code", revoked_at: at} = code when not is_nil(at) <-
           Repo.get(Boruta.Ecto.Token, row.id),
         %__MODULE__{revoked_at: nil} = g <- Repo.get(__MODULE__, id),
         true <-
           g.generation == row.api_grant_generation and g.user_id == code.sub and
             g.client_id == code.client_id,
         %User{} = user <- Repo.get(User, g.user_id),
         true <- replay?.(code) do
      retire(g, user, "code_replay")
    end
  end

  defp retire_replay(_, _), do: :ok

  defp rotate(g, user, kind, requested, issue) do
    scopes =
      if kind == :refresh and not is_nil(requested), do: canonical(requested), else: g.scopes

    if scopes == [] or scopes -- g.scopes != [], do: Repo.rollback(:invalid_scope)
    response = issue.()

    next =
      if scopes == g.scopes do
        g
      else
        retire(g, user, "scope_reduction")
        Repo.update!(Ecto.Changeset.change(g, scopes: scopes, generation: g.generation + 1))
      end

    stamp(next, response.access_token, "access_token")
    response
  end

  @doc "Retires only the authenticated client’s current credential family."
  def revoke(row, kind, authenticate) do
    transaction(fn ->
      candidate = claim(row, kind)
      client = authenticate.()

      case candidate do
        {%{client_id: ^client} = g, user} -> retire(g, user, "revoked")
        _ -> :ok
      end
    end)
  end

  @doc "Withdraws every family above a new ceiling. Empty means disconnect."
  def reduce(%{service_account: principal}, _, _) when not is_nil(principal),
    do: {:error, :not_found}

  def reduce(%{execution: execution}, _, _) when not is_nil(execution), do: {:error, :not_found}

  def reduce(%Scope{user: %User{} = user}, client, scopes) do
    transaction(fn ->
      withdraw(user, client, scopes)
    end)
  end

  def reduce(_, _, _), do: {:error, :not_found}

  defp withdraw(user, client, scopes) do
    resource = Oauth.api_url()
    lock_revision(user.id, client, true)
    if scopes -- Oauth.api_scopes() != [], do: Repo.rollback(:invalid_scope)

    {count, _} =
      Repo.delete_all(
        from c in Consent,
          where: c.user_id == ^user.id and c.client_id == ^client and c.resource == ^resource
      )

    if scopes != [], do: Consent.grant!(user, client, scopes, resource)

    grants = withdraw_families(user, client, resource, scopes)
    legacy = withdraw_legacy(user, client, resource)
    if count + length(grants) + legacy == 0 and scopes == [], do: :not_found, else: :ok
  end

  defp withdraw_families(user, client, resource, scopes) do
    grants =
      Repo.all(
        from g in __MODULE__,
          where:
            g.user_id == ^user.id and g.client_id == ^client and g.resource == ^resource and
              is_nil(g.revoked_at),
          order_by: g.id,
          lock: "FOR UPDATE"
      )

    Enum.each(grants, fn g -> if g.scopes -- scopes != [], do: retire(g, user, "withdrawn") end)

    grants
  end

  defp withdraw_legacy(user, client, resource) do
    invalidate(
      from t in TokenResource,
        where:
          t.sub == ^user.id and t.client_id == ^client and t.resource == ^resource and
            is_nil(t.api_grant_id)
    )
  end

  defp retire(g, user, reason) do
    if reason != "scope_reduction" do
      Repo.update!(Ecto.Changeset.change(g, revoked_at: DateTime.utc_now(), reason: reason))
    end

    invalidate(
      from t in TokenResource,
        where: t.api_grant_id == ^g.id and t.api_grant_generation == ^g.generation
    )

    Repo.query!("INSERT INTO oauth_api_disconnects(grant_id,generation) VALUES ($1,$2)", [
      Ecto.UUID.dump!(g.id),
      g.generation
    ])

    Audit.log(Scope.for_user(user), "oauth_grant.revoked", {"oauth_client", g.client_id},
      metadata: %{
        "resource" => g.resource,
        "grant_id" => g.id,
        "generation" => g.generation,
        "reason" => reason
      }
    )
  end

  defp invalidate(query) do
    rows =
      Repo.all(from t in query, where: is_nil(t.revoked_at), order_by: t.id, lock: "FOR UPDATE")

    now = DateTime.utc_now()

    Repo.update_all(from(t in query, where: is_nil(t.revoked_at)),
      set: [revoked_at: now, refresh_token_revoked_at: now]
    )

    Enum.each(rows, fn t ->
      {:ok, _} =
        TokenStore.invalidate(%Boruta.Oauth.Token{
          type: t.type,
          value: t.value,
          refresh_token: t.refresh_token,
          scope: t.scope
        })
    end)

    length(rows)
  end

  defp transaction(fun) do
    result = Repo.transaction(fun)

    if match?({:ok, _}, result) and not Repo.in_transaction?() do
      :telemetry.execute([:goodbase, :oauth, :committed], %{count: 1}, %{})
    end

    result
  end
end

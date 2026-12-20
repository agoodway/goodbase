defmodule GoodBase.Accounts.Impersonation do
  @moduledoc """
  One browser session acting as another user: the `impersonations` row.

  An `:account` impersonation is a member acting as another member inside
  one account. An `:installation` impersonation is a superadmin acting as any
  user who is not a superadmin, everywhere. A session finds its impersonation
  by its session token, never by anything in the cookie, so the row alone
  decides whether a request impersonates.
  """
  use Ecto.Schema

  import Ecto.Query

  alias GoodBase.Accounts
  alias GoodBase.Accounts.{Account, AccountUser, Scope, User, UserToken}
  alias GoodBase.{Audit, Authorization, Repo}

  @duration_minutes 60
  @recent_login_minutes 10
  @kinds [:account, :installation]
  @reasons [:stopped, :expired, :revoked, :logged_out]
  @start_fields [
    :kind,
    :account_id,
    :impersonator_user_id,
    :target_user_id,
    :impersonator_account_user_id,
    :target_account_user_id,
    :session_token_id,
    :started_at,
    :expires_at,
    :ended_at,
    :end_reason
  ]
  @required [
    :kind,
    :impersonator_user_id,
    :target_user_id,
    :session_token_id,
    :started_at,
    :expires_at
  ]

  @type kind :: :account | :installation
  @type reason :: :stopped | :expired | :revoked | :logged_out
  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "impersonations" do
    field :kind, Ecto.Enum, values: @kinds
    belongs_to :account, GoodBase.Accounts.Account

    field :impersonator_user_id, :binary_id
    field :target_user_id, :binary_id
    field :impersonator_account_user_id, :binary_id
    field :target_account_user_id, :binary_id
    field :session_token_id, :binary_id

    field :started_at, :utc_datetime_usec
    field :expires_at, :utc_datetime_usec
    field :ended_at, :utc_datetime_usec
    field :end_reason, Ecto.Enum, values: @reasons

    timestamps(type: :utc_datetime_usec)
  end

  @doc """
  A new row's changeset. It declares every constraint of the table, so a
  violation (a second open row for the session token, a rule broken) is an
  error result, never an exception.
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(%__MODULE__{} = impersonation, attrs) do
    impersonation
    |> Ecto.Changeset.cast(attrs, @start_fields)
    |> Ecto.Changeset.validate_required(@required)
    |> Ecto.Changeset.foreign_key_constraint(:account_id)
    |> Ecto.Changeset.foreign_key_constraint(:session_token_id)
    |> Ecto.Changeset.foreign_key_constraint(:impersonator_account_user_id)
    |> Ecto.Changeset.foreign_key_constraint(:target_account_user_id)
    |> Ecto.Changeset.unique_constraint(:session_token_id,
      name: :impersonations_open_session_token_index
    )
    |> Ecto.Changeset.check_constraint(:kind, name: :impersonations_kind_check)
    |> Ecto.Changeset.check_constraint(:account_id, name: :impersonations_account_check)
    |> Ecto.Changeset.check_constraint(:target_user_id, name: :impersonations_self_check)
    |> Ecto.Changeset.check_constraint(:expires_at, name: :impersonations_expiry_check)
    |> Ecto.Changeset.check_constraint(:end_reason, name: :impersonations_end_check)
  end

  @doc "How long an impersonation lasts, in minutes."
  @spec duration_minutes() :: pos_integer()
  def duration_minutes, do: @duration_minutes

  ## Starting

  @doc """
  Starts impersonating `target_user_id` from the session token record
  `session_token_id:`. A scope with an account starts an `:account`
  impersonation in it (`Authorization.authorize_impersonation/2`); a scope
  without one starts an `:installation` impersonation
  (`Accounts.authorize_installation_impersonation/2`).

  The session token is locked first, so starts from one session run one
  after another. Refused with `:impersonating` while the scope or the
  session already impersonates (an expired open row is ended first),
  `:stale_login` unless the session logged in within the last 10 minutes,
  `:forbidden` for a token that isn't the user's session, and the rule's own
  `:not_found` or `:forbidden`.
  """
  @spec start(Scope.t(), term(), session_token_id: Ecto.UUID.t() | nil) ::
          {:ok, t()}
          | {:error, :not_found | :forbidden | :impersonating | :stale_login}
  def start(%Scope{} = scope, target_user_id, session_token_id: token_id) do
    Repo.transaction(fn ->
      with :ok <- not_impersonating(scope),
           :ok <- lock_account_for_start(scope),
           {:ok, token} <- lock_session_token(scope.user, token_id),
           :ok <- recent_login(scope.user, token),
           {:ok, attrs} <- authorize(scope, target_user_id),
           # Last, so a refused start never ends an expired row it then rolls back.
           :ok <- no_open_row(token.id),
           {:ok, row} <- insert(attrs, token.id) do
        audit(row, "impersonation.started", %{"expires_at" => DateTime.to_iso8601(row.expires_at)})

        row
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> tap(fn
      {:ok, row} -> emit(:start, row, %{})
      _error -> :ok
    end)
  end

  defp not_impersonating(%Scope{
         service_account: nil,
         execution: nil,
         impersonator: nil,
         user: %User{}
       }),
       do: :ok

  defp not_impersonating(%Scope{user: %User{}}), do: {:error, :impersonating}
  defp not_impersonating(_scope), do: {:error, :forbidden}

  defp lock_account_for_start(%Scope{account: %Account{} = account}) do
    case Authorization.lock_account_for_access(account) do
      :ok -> :ok
      {:error, :unauthorized} -> {:error, :forbidden}
    end
  end

  defp lock_account_for_start(_scope), do: :ok

  defp lock_session_token(%User{id: user_id}, token_id) when is_binary(token_id) do
    from(t in UserToken,
      where: t.id == ^token_id and t.user_id == ^user_id and t.context == "session",
      lock: "FOR UPDATE"
    )
    |> Repo.one()
    |> case do
      %UserToken{} = token -> {:ok, token}
      nil -> {:error, :forbidden}
    end
  end

  defp lock_session_token(_user, _token_id), do: {:error, :forbidden}

  defp no_open_row(token_id) do
    case open_for_token(token_id) do
      nil ->
        :ok

      row ->
        if expired?(row) do
          end_rows(from(i in __MODULE__, where: i.id == ^row.id), :expired)
          :ok
        else
          {:error, :impersonating}
        end
    end
  end

  defp recent_login(user, token) do
    if Accounts.sudo_mode?(
         %{user | authenticated_at: token.authenticated_at},
         -@recent_login_minutes
       ),
       do: :ok,
       else: {:error, :stale_login}
  end

  defp authorize(%Scope{account: %Account{} = account} = scope, target_user_id) do
    with {:ok, %{impersonator: impersonator, target: target}} <-
           Authorization.authorize_impersonation(scope, target_user_id) do
      {:ok,
       %{
         kind: :account,
         account_id: account.id,
         impersonator_user_id: scope.user.id,
         impersonator_account_user_id: impersonator.id,
         target_user_id: target.user_id,
         target_account_user_id: target.id
       }}
    end
  end

  defp authorize(%Scope{user: user}, target_user_id) do
    with {:ok, target} <- Accounts.authorize_installation_impersonation(user, target_user_id) do
      {:ok, %{kind: :installation, impersonator_user_id: user.id, target_user_id: target.id}}
    end
  end

  defp insert(attrs, token_id) do
    now = DateTime.utc_now()

    attrs =
      Map.merge(attrs, %{
        session_token_id: token_id,
        started_at: now,
        expires_at: DateTime.add(now, @duration_minutes, :minute)
      })

    case %__MODULE__{} |> changeset(attrs) |> Repo.insert() do
      {:ok, row} -> {:ok, row}
      {:error, %Ecto.Changeset{}} -> {:error, :forbidden}
    end
  end

  ## Checking

  @doc "The open impersonation of a session token record, or `nil`. One indexed read."
  @spec open_for_token(Ecto.UUID.t() | nil) :: t() | nil
  def open_for_token(nil), do: nil

  def open_for_token(token_id),
    do:
      Repo.one(
        from i in __MODULE__, where: i.session_token_id == ^token_id and is_nil(i.ended_at)
      )

  @doc """
  The open impersonation of a session, found by its session token value, or
  `nil`. One indexed read; runs on every browser request.
  """
  @spec open_for_session(binary() | nil) :: t() | nil
  def open_for_session(token) when is_binary(token) do
    Repo.one(
      from i in __MODULE__,
        join: t in UserToken,
        on: t.id == i.session_token_id,
        where: t.token == ^token and t.context == "session" and is_nil(i.ended_at)
    )
  end

  def open_for_session(nil), do: nil

  @doc "Reloads a row by id, or `nil`."
  @spec get(Ecto.UUID.t()) :: t() | nil
  def get(id), do: Repo.get(__MODULE__, id)

  @doc """
  Whether `row` still lets `user`, its impersonator, act as its target.
  Returns the scope's impersonator and the target's user and membership
  (`nil` for an installation impersonation). An expired row, or one whose
  rule now refuses (`Authorization.authorize_impersonation/2` from the
  impersonator's own scope in the account, or
  `Accounts.authorize_installation_impersonation/2`), is ended here as
  `:expired` or `:revoked`. A row already ended is `:ended`.
  """
  @spec check(t(), User.t()) ::
          {:ok, Scope.impersonator(), %{user: User.t(), account_user: AccountUser.t() | nil}}
          | {:error, :expired | :revoked | :ended}
  def check(%__MODULE__{ended_at: %DateTime{}}, _user), do: {:error, :ended}

  def check(%__MODULE__{} = row, %User{} = user) do
    cond do
      row.impersonator_user_id != user.id -> end_with(row, :revoked)
      expired?(row) -> end_with(row, :expired)
      true -> check_rule(row, user)
    end
  end

  defp check_rule(%__MODULE__{kind: :account} = row, user) do
    with %Account{} = account <- Repo.get(Account, row.account_id),
         {:ok, scope} <- Authorization.load_scope(Scope.for_user(user), account),
         {:ok, %{impersonator: impersonator, target: target, target_user: target_user}}
         when target.id == row.target_account_user_id <-
           Authorization.authorize_impersonation(scope, row.target_user_id) do
      {:ok, impersonator(row, user, impersonator), %{user: target_user, account_user: target}}
    else
      _ -> end_with(row, :revoked)
    end
  end

  defp check_rule(%__MODULE__{kind: :installation} = row, user) do
    case Accounts.authorize_installation_impersonation(user, row.target_user_id) do
      {:ok, target} -> {:ok, impersonator(row, user, nil), %{user: target, account_user: nil}}
      {:error, _reason} -> end_with(row, :revoked)
    end
  end

  defp impersonator(row, user, account_user) do
    %{
      kind: row.kind,
      user: user,
      account_user: account_user,
      impersonation_id: row.id,
      expires_at: row.expires_at
    }
  end

  defp expired?(row), do: DateTime.compare(row.expires_at, DateTime.utc_now()) != :gt

  defp end_with(row, reason) do
    end_rows(from(i in __MODULE__, where: i.id == ^row.id), reason)
    {:error, reason}
  end

  ## Ending

  @doc """
  Ends every open impersonation that `user` started from the session token
  record, with `reason`. Returns the rows it ended: none when the user owns
  none, or they had ended already.
  """
  @spec stop(User.t(), Ecto.UUID.t() | nil, reason()) :: {:ok, [t()]}
  def stop(%User{id: user_id}, token_id, reason)
      when is_binary(token_id) and reason in @reasons do
    {:ok,
     end_rows(
       from(i in __MODULE__,
         where: i.session_token_id == ^token_id and i.impersonator_user_id == ^user_id
       ),
       reason
     )}
  end

  def stop(_user, _token_id, _reason), do: {:ok, []}

  @doc """
  Ends the open impersonations of the session token records with `reason`.
  Call it before deleting the tokens: a row whose token is gone stays open
  in the table, although it never authorizes.
  """
  @spec end_for_tokens([Ecto.UUID.t()], reason()) :: :ok
  def end_for_tokens(token_ids, reason) when is_list(token_ids) and reason in @reasons do
    end_rows(from(i in __MODULE__, where: i.session_token_id in ^token_ids), reason)
    :ok
  end

  @doc "Ends account impersonations started by or acting as a locked membership."
  @spec end_for_account_member(AccountUser.t()) :: :ok
  def end_for_account_member(%AccountUser{id: id, account_id: account_id}) do
    end_rows(
      from(i in __MODULE__,
        where: i.account_id == ^account_id,
        where: i.impersonator_account_user_id == ^id or i.target_account_user_id == ^id
      ),
      :revoked
    )

    :ok
  end

  @doc """
  Moves the open impersonation of one session token record to another of the
  same user, keeping its expiry. For a session that replaces its token.
  """
  @spec rebind(Ecto.UUID.t() | nil, Ecto.UUID.t() | nil) :: :ok
  def rebind(old_id, new_id) when is_binary(old_id) and is_binary(new_id) do
    Repo.update_all(
      from(i in __MODULE__, where: i.session_token_id == ^old_id and is_nil(i.ended_at)),
      set: [session_token_id: new_id, updated_at: DateTime.utc_now()]
    )

    :ok
  end

  def rebind(_old_id, _new_id), do: :ok

  # The only writer of `ended_at`: idempotent, as an ended row never matches.
  defp end_rows(query, reason) do
    now = DateTime.utc_now()

    {:ok, rows} =
      Repo.transact(fn ->
        {_count, rows} =
          Repo.update_all(
            from(i in query, where: is_nil(i.ended_at), select: i),
            set: [ended_at: now, end_reason: reason, updated_at: now]
          )

        Enum.each(rows, &audit(&1, "impersonation.ended", %{"reason" => to_string(reason)}))
        {:ok, rows}
      end)

    Enum.each(rows, &emit(:stop, &1, %{reason: reason}))
    rows
  end

  # Recorded as the person impersonating, in the account for the account kind,
  # on the user impersonated.
  defp audit(row, action, metadata) do
    actor = %Scope{
      user: %User{id: row.impersonator_user_id},
      account: row.account_id && %Account{id: row.account_id}
    }

    Audit.log(actor, action, {"user", row.target_user_id},
      metadata:
        Map.merge(%{"impersonation_id" => row.id, "kind" => to_string(row.kind)}, metadata)
    )
  end

  defp emit(event, row, extra) do
    :telemetry.execute(
      [:goodbase, :impersonation, event],
      %{system_time: System.system_time()},
      Map.merge(
        %{
          impersonation_id: row.id,
          kind: row.kind,
          account_id: row.account_id,
          impersonator_user_id: row.impersonator_user_id,
          target_user_id: row.target_user_id
        },
        extra
      )
    )
  end
end

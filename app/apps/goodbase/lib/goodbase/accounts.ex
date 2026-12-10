defmodule GoodBase.Accounts do
  @moduledoc """
  The Accounts context.
  """

  import Ecto.Query, warn: false
  alias GoodBase.Repo

  alias GoodBase.Accounts.{
    Account,
    AccountUser,
    Impersonation,
    Scope,
    User,
    UserNotifier,
    UserToken
  }

  alias GoodBase.Audit
  alias GoodBase.Authorization
  alias GoodBase.Authorization.{AccountUserRole, Role}
  alias GoodBase.Notifications

  ## Database getters

  @doc """
  Gets a user by email.

  ## Examples

      iex> get_user_by_email("foo@example.com")
      %User{}

      iex> get_user_by_email("unknown@example.com")
      nil

  """
  def get_user_by_email(email) when is_binary(email) do
    Repo.get_by(User, email: email)
  end

  @doc """
  Gets a user by email and password.

  ## Examples

      iex> get_user_by_email_and_password("foo@example.com", "correct_password")
      %User{}

      iex> get_user_by_email_and_password("foo@example.com", "invalid_password")
      nil

  """
  def get_user_by_email_and_password(email, password)
      when is_binary(email) and is_binary(password) do
    user = Repo.get_by(User, email: email)
    if User.valid_password?(user, password), do: user
  end

  @doc """
  Gets a single user.

  Raises `Ecto.NoResultsError` if the User does not exist.

  ## Examples

      iex> get_user!(123)
      %User{}

      iex> get_user!(456)
      ** (Ecto.NoResultsError)

  """
  def get_user!(id), do: Repo.get!(User, id)

  @doc """
  Gets a single user. Returns nil for an unknown or malformed id.
  """
  @spec get_user(term()) :: User.t() | nil
  def get_user(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> Repo.get(User, uuid)
      :error -> nil
    end
  end

  ## User registration

  @doc """
  Registers a user.

  On success it emits the telemetry event
  `[:goodbase, :accounts, :user_registered]` with `%{user: user}` as
  metadata, so another app can react to a sign-up without upstream naming it.

  ## Examples

      iex> register_user(%{field: value})
      {:ok, %User{}}

      iex> register_user(%{field: bad_value})
      {:error, %Ecto.Changeset{}}

  """
  def register_user(attrs) do
    with {:ok, user} <- %User{} |> User.email_changeset(attrs) |> Repo.insert() do
      :telemetry.execute([:goodbase, :accounts, :user_registered], %{}, %{user: user})
      {:ok, user}
    end
  end

  ## Superadmin

  @doc """
  Sets or clears the superadmin flag on a user.

  This is the only writer of the flag. No form changeset casts it, so it can
  be set only from a console or the seeds.
  """
  @spec set_superadmin(User.t(), boolean()) :: {:ok, User.t()} | {:error, Ecto.Changeset.t()}
  def set_superadmin(%User{} = user, superadmin) when is_boolean(superadmin) do
    user
    |> Ecto.Changeset.change(superadmin: superadmin)
    |> Repo.update()
  end

  @doc """
  Whether `user` may act as the user `target_user_id` across the
  installation (`GoodBase.Accounts.Impersonation`), from the database: the
  caller must be a superadmin, otherwise `:forbidden` for any target; the
  target must be another existing user, otherwise `:not_found`; and the
  target must not be a superadmin, otherwise `:forbidden`.
  """
  @spec authorize_installation_impersonation(User.t(), term()) ::
          {:ok, User.t()} | {:error, :not_found | :forbidden}
  def authorize_installation_impersonation(%User{} = user, target_user_id) do
    with :ok <- superadmin_authority(user),
         {:ok, id} <- Ecto.UUID.cast(target_user_id || ""),
         true <- id != user.id,
         %User{} = target <- Repo.get(User, id) do
      if target.superadmin, do: {:error, :forbidden}, else: {:ok, target}
    else
      {:error, :forbidden} -> {:error, :forbidden}
      _ -> {:error, :not_found}
    end
  end

  @doc """
  The users among `user_ids` that `user` may impersonate across the
  installation: exactly those `authorize_installation_impersonation/2`
  accepts, in two queries.
  """
  @spec impersonatable_user_ids(User.t(), [term()]) :: MapSet.t(Ecto.UUID.t())
  def impersonatable_user_ids(%User{} = user, user_ids) do
    case superadmin_authority(user) do
      :ok ->
        ids = for id <- user_ids, {:ok, id} <- [Ecto.UUID.cast(id || "")], id != user.id, do: id

        from(u in User, where: u.id in ^ids and not u.superadmin, select: u.id)
        |> Repo.all()
        |> MapSet.new()

      {:error, :forbidden} ->
        MapSet.new()
    end
  end

  @doc """
  Users whose email contains `query`, ignoring case and treating `%` and `_`
  literally, ordered by email, each with how many accounts they belong to.
  For the operator's user list. `limit:` defaults to 50.
  """
  @spec search_users(String.t(), keyword()) :: [
          %{user: User.t(), account_count: non_neg_integer()}
        ]
  def search_users(query, opts) when is_binary(query) do
    pattern = "%" <> String.replace(query, ~r/[\\%_]/, "\\\\\\0") <> "%"

    from(u in User,
      left_join: au in AccountUser,
      on: au.user_id == u.id,
      where: ilike(u.email, ^pattern),
      group_by: u.id,
      order_by: [asc: fragment("lower(?)", u.email), asc: u.id],
      limit: ^Keyword.get(opts, :limit, 50),
      select: %{user: u, account_count: count(au.id)}
    )
    |> Repo.all()
  end

  defp superadmin_authority(%User{id: id}) do
    if Repo.exists?(from u in User, where: u.id == ^id and u.superadmin),
      do: :ok,
      else: {:error, :forbidden}
  end

  ## Settings

  @doc """
  Checks whether the user is in sudo mode.

  The user is in sudo mode when the last authentication was done no further
  than 20 minutes ago. The limit can be given as second argument in minutes.
  """
  def sudo_mode?(user, minutes \\ -20)

  def sudo_mode?(%User{authenticated_at: ts}, minutes) when is_struct(ts, NaiveDateTime) do
    NaiveDateTime.after?(ts, NaiveDateTime.utc_now() |> NaiveDateTime.add(minutes, :minute))
  end

  def sudo_mode?(_user, _minutes), do: false

  @doc """
  Returns an `%Ecto.Changeset{}` for changing the user email.

  See `GoodBase.Accounts.User.email_changeset/3` for a list of supported options.

  ## Examples

      iex> change_user_email(user)
      %Ecto.Changeset{data: %User{}}

  """
  def change_user_email(user, attrs \\ %{}, opts \\ []) do
    User.email_changeset(user, attrs, opts)
  end

  @doc """
  Updates the user email using the given token.

  If the token matches, the user email is updated and the token is deleted.
  """
  def update_user_email(user, token) do
    context = "change:#{user.email}"

    Repo.transact(fn ->
      with {:ok, query} <- UserToken.verify_change_email_token_query(token, context),
           %UserToken{sent_to: email} <- Repo.one(query),
           {:ok, user} <- Repo.update(User.email_changeset(user, %{email: email})),
           {_count, _result} <-
             Repo.delete_all(from(UserToken, where: [user_id: ^user.id, context: ^context])) do
        {:ok, user}
      else
        _ -> {:error, :transaction_aborted}
      end
    end)
  end

  @doc """
  Returns an `%Ecto.Changeset{}` for changing the user password.

  See `GoodBase.Accounts.User.password_changeset/3` for a list of supported options.

  ## Examples

      iex> change_user_password(user)
      %Ecto.Changeset{data: %User{}}

  """
  def change_user_password(user, attrs \\ %{}, opts \\ []) do
    User.password_changeset(user, attrs, opts)
  end

  @doc """
  Updates the user password.

  Returns a tuple with the updated user, as well as a list of expired tokens.

  ## Examples

      iex> update_user_password(user, %{password: ...})
      {:ok, {%User{}, [...]}}

      iex> update_user_password(user, %{password: "too short"})
      {:error, %Ecto.Changeset{}}

  """
  def update_user_password(user, attrs) do
    user
    |> User.password_changeset(attrs)
    |> update_user_and_delete_all_tokens()
  end

  @doc """
  Returns an `%Ecto.Changeset{}` for changing the user's preferences
  (`time_zone`).
  """
  @spec change_user_preferences(User.t(), map()) :: Ecto.Changeset.t()
  def change_user_preferences(%User{} = user, attrs \\ %{}) do
    User.preferences_changeset(user, attrs)
  end

  @doc """
  Updates the scope's user's preferences (`time_zone`).

  Refused while the scope is impersonating another user, because a user's
  preferences follow them across every account.
  """
  @spec update_user_preferences(Scope.t(), map()) ::
          {:ok, User.t()} | {:error, Ecto.Changeset.t() | :unauthorized}
  def update_user_preferences(%Scope{impersonator: %{}}, _attrs), do: {:error, :unauthorized}

  def update_user_preferences(%Scope{user: %User{} = user} = scope, attrs) when is_map(attrs) do
    Repo.transaction(fn ->
      case user |> User.preferences_changeset(attrs) |> Repo.update() do
        {:ok, updated} ->
          :ok =
            Audit.log(scope, "user.preferences_updated", {"user", updated.id},
              metadata: %{"time_zone" => updated.time_zone}
            )

          updated

        {:error, changeset} ->
          Repo.rollback(changeset)
      end
    end)
  end

  def update_user_preferences(_scope, _attrs), do: {:error, :unauthorized}

  @doc """
  Returns an `%Ecto.Changeset{}` for changing an account's settings
  (`time_zone`).
  """
  @spec change_account_settings(Account.t(), map()) :: Ecto.Changeset.t()
  def change_account_settings(%Account{} = account, attrs \\ %{}) do
    Account.settings_changeset(account, attrs)
  end

  @doc """
  Updates the scope's account's settings (`time_zone`). Needs `account:manage`.
  """
  @spec update_account_settings(Scope.t(), map()) ::
          {:ok, Account.t()} | {:error, Ecto.Changeset.t() | :unauthorized}
  def update_account_settings(%Scope{} = scope, attrs) when is_map(attrs) do
    Authorization.change_permissions(scope, "account:manage", fn _resolved ->
      account = Repo.get!(Account, scope.account.id)

      with {:ok, updated} <- account |> Account.settings_changeset(attrs) |> Repo.update() do
        :ok =
          Audit.log(scope, "account.settings_updated", {"account", updated.id},
            metadata: %{"time_zone" => updated.time_zone}
          )

        {:ok, updated}
      end
    end)
  end

  ## Session

  @doc "The id of a session token's record, or `nil` when there is none."
  @spec session_token_id(binary() | nil) :: Ecto.UUID.t() | nil
  def session_token_id(token) when is_binary(token) do
    Repo.one(
      from t in UserToken, where: t.token == ^token and t.context == "session", select: t.id
    )
  end

  def session_token_id(nil), do: nil

  @doc """
  Generates a session token.
  """
  def generate_user_session_token(user) do
    {token, user_token} = UserToken.build_session_token(user)
    Repo.insert!(user_token)
    token
  end

  @doc """
  Gets the user with the given signed token.

  If the token is valid `{user, token_inserted_at}` is returned, otherwise `nil` is returned.
  """
  def get_user_by_session_token(token) do
    {:ok, query} = UserToken.verify_session_token_query(token)
    Repo.one(query)
  end

  @doc """
  Gets the user with the given magic link token.
  """
  def get_user_by_magic_link_token(token) do
    with {:ok, query} <- UserToken.verify_magic_link_token_query(token),
         {user, _token} <- Repo.one(query) do
      user
    else
      _ -> nil
    end
  end

  @doc """
  Logs the user in by magic link.

  There are three cases to consider:

  1. The user has already confirmed their email. They are logged in
     and the magic link is expired.

  2. The user has not confirmed their email and no password is set.
     In this case, the user gets confirmed, logged in, and all tokens -
     including session ones - are expired. In theory, no other tokens
     exist but we delete all of them for best security practices.

  3. The user has not confirmed their email but a password is set.
     This cannot happen in the default implementation but may be the
     source of security pitfalls. See the "Mixing magic link and password registration" section of
     `mix help phx.gen.auth`.
  """
  def login_user_by_magic_link(token) do
    {:ok, query} = UserToken.verify_magic_link_token_query(token)

    case Repo.one(query) do
      # Prevent session fixation attacks by disallowing magic links for unconfirmed users with password
      {%User{confirmed_at: nil, hashed_password: hash}, _token} when not is_nil(hash) ->
        raise """
        magic link log in is not allowed for unconfirmed users with a password set!

        This cannot happen with the default implementation, which indicates that you
        might have adapted the code to a different use case. Please make sure to read the
        "Mixing magic link and password registration" section of `mix help phx.gen.auth`.
        """

      {%User{confirmed_at: nil} = user, _token} ->
        user
        |> User.confirm_changeset()
        |> update_user_and_delete_all_tokens()

      {user, token} ->
        Repo.delete!(token)
        {:ok, {user, []}}

      nil ->
        {:error, :not_found}
    end
  end

  @doc ~S"""
  Delivers the update email instructions to the given user.

  ## Examples

      iex> deliver_user_update_email_instructions(user, current_email, &url(~p"/users/settings/confirm-email/#{&1}"))
      {:ok, %{to: ..., body: ...}}

  """
  def deliver_user_update_email_instructions(%User{} = user, current_email, update_email_url_fun)
      when is_function(update_email_url_fun, 1) do
    {encoded_token, user_token} = UserToken.build_email_token(user, "change:#{current_email}")

    Repo.insert!(user_token)
    UserNotifier.deliver_update_email_instructions(user, update_email_url_fun.(encoded_token))
  end

  @doc """
  Delivers the magic link login instructions to the given user.
  """
  def deliver_login_instructions(%User{} = user, magic_link_url_fun)
      when is_function(magic_link_url_fun, 1) do
    {encoded_token, user_token} = UserToken.build_email_token(user, "login")
    Repo.insert!(user_token)
    UserNotifier.deliver_login_instructions(user, magic_link_url_fun.(encoded_token))
  end

  @doc """
  Deletes the signed token with the given context.
  """
  def delete_user_session_token(token) do
    Repo.delete_all(from(UserToken, where: [token: ^token, context: "session"]))
    :ok
  end

  ## Token helper

  defp update_user_and_delete_all_tokens(changeset) do
    Repo.transact(fn ->
      with {:ok, user} <- Repo.update(changeset) do
        tokens_to_expire = Repo.all_by(UserToken, user_id: user.id)
        token_ids = Enum.map(tokens_to_expire, & &1.id)

        :ok = Impersonation.end_for_tokens(token_ids, :logged_out)
        Repo.delete_all(from(t in UserToken, where: t.id in ^token_ids))

        {:ok, {user, tokens_to_expire}}
      end
    end)
  end

  ## Accounts

  @doc """
  Lists the active accounts a user belongs to, sorted by account name.
  """
  @spec list_user_accounts(User.t()) :: [Account.t()]
  def list_user_accounts(%User{} = user) do
    AccountUser
    |> where([au], au.user_id == ^user.id)
    |> join(:inner, [au], a in Account, on: au.account_id == a.id)
    |> where([au, a], a.status == :active)
    |> select([au, a], a)
    |> order_by([au, a], asc: a.name)
    |> Repo.all()
  end

  @doc """
  Lists all of a user's account memberships, preloaded with each account
  (active or suspended) and the user's ordered roles in that account.
  """
  @spec list_user_memberships(User.t()) :: [AccountUser.t()]
  def list_user_memberships(%User{id: user_id}) do
    roles_query = Authorization.order_roles(Role)

    from(au in AccountUser,
      where: au.user_id == ^user_id,
      join: a in assoc(au, :account),
      order_by: [asc: a.name, asc: a.id],
      preload: [account: a, roles: ^roles_query]
    )
    |> Repo.all()
  end

  @doc """
  Gets a single account by ID. Returns `nil` when it does not exist.
  """
  def get_account(id) when is_binary(id) do
    Repo.get(Account, id)
  end

  @doc """
  Gets a single account by its slug. Returns `nil` when it does not exist.
  """
  @spec get_account_by_slug(String.t()) :: Account.t() | nil
  def get_account_by_slug(slug) when is_binary(slug) do
    Repo.get_by(Account, slug: slug)
  end

  @doc """
  Gets an active account by its slug. Returns `nil` when there is none.
  """
  @spec get_active_account_by_slug(String.t()) :: Account.t() | nil
  def get_active_account_by_slug(slug) when is_binary(slug) do
    Repo.get_by(Account, slug: slug, status: :active)
  end

  @doc """
  Maps account ids to account names, in one query.

  Ids with no account are absent from the result.
  """
  @spec account_names([Ecto.UUID.t()]) :: %{Ecto.UUID.t() => String.t()}
  def account_names([]), do: %{}

  def account_names(ids) when is_list(ids) do
    Account
    |> where([a], a.id in ^ids)
    |> select([a], {a.id, a.name})
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  Gets the membership for a user and account pair.

  Returns `nil` when the user does not belong to the account.
  """
  def get_account_user(%User{} = user, %Account{} = account) do
    Repo.get_by(AccountUser, user_id: user.id, account_id: account.id)
  end

  @doc """
  Creates an account and seeds its Owner, Admin and Member roles, in one
  transaction.
  """
  @spec create_account(map()) :: {:ok, Account.t()} | {:error, Ecto.Changeset.t()}
  def create_account(attrs \\ %{}) do
    Repo.transaction(fn -> insert_account_with_roles(attrs) end)
  end

  @doc """
  Creates an account like `create_account/1` and adds the user as a member
  holding the Owner role.
  """
  @spec create_account_with_owner(map(), User.t()) ::
          {:ok, Account.t()} | {:error, Ecto.Changeset.t()}
  def create_account_with_owner(attrs, %User{} = user) do
    Repo.transaction(fn ->
      {account, [owner | _]} = insert_account_with_roles(attrs, :roles)

      case create_account_user(%{user_id: user.id, account_id: account.id}) do
        {:ok, account_user} ->
          :ok = Authorization.assign_initial_roles(account_user, [owner])
          account

        {:error, changeset} ->
          Repo.rollback(changeset)
      end
    end)
  end

  defp insert_account_with_roles(attrs) do
    {account, _roles} = insert_account_with_roles(attrs, :roles)
    account
  end

  defp insert_account_with_roles(attrs, :roles) do
    with {:ok, account} <- %Account{} |> Account.changeset(attrs) |> Repo.insert(),
         {:ok, roles} <- Authorization.seed_roles(account) do
      {account, roles}
    else
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  @doc """
  Creates a membership linking a user to an account.

  Unguarded: it checks no permission and assigns no roles. For account
  creation, seeds and tests only, like
  `GoodBase.Authorization.assign_initial_roles/2`. Use `invite_user_to_account/3`
  to add a member on someone's behalf.
  """
  def create_account_user(attrs \\ %{}) do
    %AccountUser{}
    |> AccountUser.changeset(attrs)
    |> Repo.insert()
  end

  ## Account members

  @doc """
  Lists an account's memberships with their users and roles (at most 200).
  The roles are loaded in a second query, ordered like
  `GoodBase.Authorization.list_roles/1`.

  ## Options

    * `:email` - `{:contains, text}` (ignoring case, `%` and `_` taken
      literally) or `{:eq, text}` (the whole email, ignoring case)
    * `:role_id` - only members holding this role; each still lists every
      role it holds
    * `:sort` - `{:joined | :email, :asc | :desc}`; oldest first by default
  """
  @spec list_account_members(Ecto.UUID.t(), keyword()) :: [AccountUser.t()]
  def list_account_members(account_id, opts \\ []) do
    roles_query = Authorization.order_roles(Role)

    from(au in AccountUser,
      as: :member,
      where: au.account_id == ^account_id,
      join: u in assoc(au, :user),
      as: :user,
      limit: 200,
      preload: [user: u, roles: ^roles_query]
    )
    |> filter_members(opts)
    |> order_members(Keyword.get(opts, :sort, {:joined, :asc}))
    |> Repo.all()
  end

  defp filter_members(query, opts) do
    Enum.reduce(opts, query, fn
      {:email, {:contains, text}}, query ->
        pattern = "%" <> String.replace(text, ~r/[\\%_]/, "\\\\\\0") <> "%"
        where(query, [user: u], ilike(u.email, ^pattern))

      {:email, {:eq, text}}, query ->
        where(query, [user: u], u.email == ^text)

      {:role_id, role_id}, query ->
        where(
          query,
          [au],
          exists(
            from aur in AccountUserRole,
              where: aur.account_user_id == parent_as(:member).id and aur.role_id == ^role_id
          )
        )

      {:sort, _sort}, query ->
        query
    end)
  end

  defp order_members(query, {:joined, direction}),
    do: order_by(query, [au], [{^direction, au.inserted_at}, {^direction, au.id}])

  defp order_members(query, {:email, direction}),
    do:
      order_by(query, [user: u], [
        {^direction, fragment("lower(?)", u.email)},
        {^direction, u.id}
      ])

  @doc """
  Gets one membership of the account by its id, with its user and roles.

  A membership of another account, or an id that is not a UUID, is not found.
  """
  @spec get_account_member(Ecto.UUID.t(), String.t()) ::
          {:ok, AccountUser.t()} | {:error, :not_found}
  def get_account_member(account_id, id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %AccountUser{} = account_user <-
           Repo.one(
             from au in AccountUser,
               where: au.id == ^uuid and au.account_id == ^account_id,
               preload: [:user, :roles]
           ) do
      {:ok, account_user}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Adds the user with this email to the account, registering the email first
  when no user has it, and gives them the roles `role_ids`. Nothing is stored
  when any step fails.

  Needs `members:invite`. A non-empty `role_ids` also needs
  `members:assign_roles`, and the caller must cover each role. Returns the
  membership with its user. The error changeset is the user's (a bad email) or
  the membership's (already a member: a `:user_id` error with
  `constraint: :unique`). A role of another account is `:not_found`.
  """
  @spec invite_user_to_account(Scope.t(), String.t(), [String.t()]) ::
          {:ok, AccountUser.t()} | {:error, Ecto.Changeset.t() | :unauthorized | :not_found}
  def invite_user_to_account(%Scope{} = scope, email, role_ids)
      when is_binary(email) and is_list(role_ids) do
    Authorization.change_permissions(scope, "members:invite", fn resolved ->
      with {:ok, roles} <- invite_roles(resolved, scope.account.id, role_ids),
           {:ok, user} <- find_or_register_user(email),
           {:ok, account_user} <-
             create_account_user(%{account_id: scope.account.id, user_id: user.id}) do
        :ok = Authorization.assign_initial_roles(account_user, roles)
        notify_member_added(scope, account_user, user)

        :ok =
          Audit.log(scope, "member.invited", {"account_user", account_user.id},
            metadata: %{"user_id" => user.id, "role_ids" => Enum.map(roles, & &1.id)}
          )

        {:ok, %{account_user | user: user}}
      end
    end)
  end

  defp notify_member_added(scope, account_user, user) do
    account_id = scope.account.id
    subject = {"account_user", account_user.id}

    {:ok, _} =
      Notifications.notify(account_id, "members:added", [user.id],
        subject: subject,
        actor_user_id: scope.user.id,
        dedupe_key: "added:#{account_user.id}"
      )

    others =
      Repo.all(
        from au in AccountUser,
          where: au.account_id == ^account_id and au.user_id != ^user.id,
          select: au.user_id
      )

    {:ok, _} =
      Notifications.notify(account_id, "members:joined", others,
        subject: subject,
        params: %{"email" => user.email},
        actor_user_id: scope.user.id,
        dedupe_key: "joined:#{account_user.id}"
      )
  end

  defp invite_roles(_resolved, _account_id, []), do: {:ok, []}

  defp invite_roles(resolved, account_id, role_ids) do
    if MapSet.member?(resolved.permissions, "members:assign_roles"),
      do: Authorization.fetch_assignable_roles(resolved, account_id, role_ids),
      else: {:error, :unauthorized}
  end

  defp find_or_register_user(email) do
    case get_user_by_email(email) do
      nil -> register_user(%{email: email})
      user -> {:ok, user}
    end
  end

  @doc """
  Removes a membership of the scope's account. Needs `members:remove`, and the
  caller must cover every role the member holds, so only an owner removes an
  Owner holder. You cannot remove yourself, and the last Owner holder cannot
  be removed.
  """
  @spec delete_account_member(Scope.t(), String.t()) ::
          :ok | {:error, :not_found | :self | :unauthorized | :last_owner}
  def delete_account_member(%Scope{} = scope, account_user_id) do
    result =
      Authorization.change_permissions(scope, "members:remove", fn resolved ->
        with {:ok, target} <- Authorization.lock_member(scope, account_user_id),
             :ok <- guard_not_self(scope, target),
             :ok <- Authorization.guard_member_change(resolved, target),
             :ok <- guard_owner_leaving(scope, target) do
          delete_member(scope, target)
        end
      end)

    case result do
      {:ok, {deleted, pages}} ->
        GoodBase.Views.broadcast_personal(deleted.account_id, deleted.user_id, pages)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Returns the page types whose personal views went with the member, to broadcast once committed.
  defp delete_member(scope, target) do
    :ok = GoodBase.Notifications.delete_member_data(target.account_id, target.user_id)
    {:ok, pages} = GoodBase.Views.delete_personal_views(target.account_id, target.user_id)

    :ok =
      Audit.log(scope, "member.removed", {"account_user", target.id},
        metadata: %{"user_id" => target.user_id}
      )

    with {:ok, deleted} <- Repo.delete(target), do: {:ok, {deleted, pages}}
  end

  defp guard_not_self(scope, target),
    do: if(target.user_id == scope.user.id, do: {:error, :self}, else: :ok)

  defp guard_owner_leaving(scope, target) do
    if Enum.any?(target.roles, &Role.owner?/1),
      do: Authorization.guard_last_owner(scope.account.id, target.id),
      else: :ok
  end

  @doc """
  Emails a member that they were added to the account. `dashboard_url` is
  the account's address, built by the caller.
  """
  def deliver_account_user_added_notification(
        %AccountUser{user: %User{} = user},
        %Account{} = account,
        dashboard_url
      )
      when is_binary(dashboard_url) do
    UserNotifier.deliver_account_user_added_notification(user, account, dashboard_url)
  end

  ## API keys

  alias GoodBase.Accounts.ApiKey

  @doc """
  Creates an API key for a membership. `attrs` may hold `name`, `scopes`
  (`["api:read"]` by default; see `GoodBase.Accounts.ApiKey.scopes/0`) and
  `expires_at`.

  Returns the key and its token. The token cannot be read again afterwards.
  """
  @spec create_api_key(AccountUser.t(), map()) ::
          {:ok, {ApiKey.t(), String.t()}} | {:error, Ecto.Changeset.t()}
  def create_api_key(%AccountUser{id: account_user_id} = account_user, attrs) do
    changeset = ApiKey.changeset(%ApiKey{account_user_id: account_user_id}, attrs)
    token = ApiKey.generate_token()

    Repo.transaction(fn ->
      changeset
      |> Ecto.Changeset.put_change(:token_prefix, ApiKey.token_prefix(token))
      |> Ecto.Changeset.put_change(:token_hash, ApiKey.hash_token(token))
      |> Repo.insert()
      |> case do
        {:ok, api_key} ->
          :ok =
            Audit.log(account_user, "api_key.created", {"api_key", api_key.id},
              metadata: %{"name" => api_key.name, "scopes" => api_key.scopes}
            )

          {api_key, token}

        {:error, changeset} ->
          Repo.rollback(changeset)
      end
    end)
  end

  @doc """
  Lists a membership's API keys, newest first, revoked ones included.
  """
  @spec list_api_keys(AccountUser.t()) :: [ApiKey.t()]
  def list_api_keys(%AccountUser{id: account_user_id}) do
    Repo.all(
      from k in ApiKey,
        where: k.account_user_id == ^account_user_id,
        order_by: [desc: k.inserted_at, desc: k.id]
    )
  end

  @doc """
  Fetches one of a membership's API keys. Another membership's key, or an id
  that is not a UUID, is `{:error, :not_found}`.
  """
  @spec get_api_key(AccountUser.t(), term()) :: {:ok, ApiKey.t()} | {:error, :not_found}
  def get_api_key(%AccountUser{id: account_user_id}, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %ApiKey{} = api_key <- Repo.get_by(ApiKey, id: id, account_user_id: account_user_id) do
      {:ok, api_key}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Lists every API key in an account, newest first, revoked ones included,
  with the member who owns each (`account_user.user`) loaded.

  For a member who holds `api_keys:manage`; the caller checks that.
  """
  @spec list_account_api_keys(Account.t()) :: [ApiKey.t()]
  def list_account_api_keys(%Account{id: account_id}) do
    Repo.all(
      from k in ApiKey,
        join: au in assoc(k, :account_user),
        where: au.account_id == ^account_id,
        order_by: [desc: k.inserted_at, desc: k.id],
        preload: [account_user: :user]
    )
  end

  @doc """
  Fetches any member's API key in an account. A key in another account, or
  an id that is not a UUID, is `{:error, :not_found}`.

  For a member who holds `api_keys:manage`; the caller checks that.
  """
  @spec get_account_api_key(Account.t(), term()) :: {:ok, ApiKey.t()} | {:error, :not_found}
  def get_account_api_key(%Account{id: account_id}, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %ApiKey{} = api_key <-
           Repo.one(
             from k in ApiKey,
               join: au in assoc(k, :account_user),
               where: k.id == ^id and au.account_id == ^account_id
           ) do
      {:ok, api_key}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Revokes an API key. A revoked key no longer authenticates.

  Pass the scope of the member revoking it to record that in the audit log.
  """
  @spec revoke_api_key(ApiKey.t(), Scope.t() | nil) ::
          {:ok, ApiKey.t()} | {:error, Ecto.Changeset.t()}
  def revoke_api_key(%ApiKey{} = api_key, scope \\ nil) do
    Repo.transaction(fn ->
      case api_key |> Ecto.Changeset.change(status: :revoked) |> Repo.update() do
        {:ok, revoked} ->
          :ok = audit_revoked(scope, revoked)
          revoked

        {:error, changeset} ->
          Repo.rollback(changeset)
      end
    end)
  end

  defp audit_revoked(nil, _api_key), do: :ok

  defp audit_revoked(scope, api_key),
    do: Audit.log(scope, "api_key.revoked", {"api_key", api_key.id})

  @doc """
  Finds the active, unexpired key for a token, with its membership, user and
  account loaded. Anything else is `{:error, :invalid_token}`.

  The caller still decides whether that user and account may use the API
  (confirmed email, active account).
  """
  @spec verify_api_token(term()) :: {:ok, ApiKey.t()} | {:error, :invalid_token}
  def verify_api_token(token) do
    with true <- ApiKey.token_format?(token),
         %ApiKey{} = api_key <-
           Repo.one(
             from k in ApiKey,
               where: k.token_hash == ^ApiKey.hash_token(token) and k.status == :active,
               where: is_nil(k.expires_at) or k.expires_at > ^DateTime.utc_now(),
               preload: [account_user: [:user, :account]]
           ) do
      {:ok, api_key}
    else
      _ -> {:error, :invalid_token}
    end
  end

  @doc """
  Records that a key was just used. Writes at most once a minute per key, so
  a busy key does not cost a write on every request.
  """
  @spec touch_api_key(ApiKey.t()) :: :ok
  def touch_api_key(%ApiKey{id: id, last_used_at: last_used_at}) do
    now = DateTime.utc_now(:second)
    stale_before = DateTime.add(now, -60)

    if is_nil(last_used_at) or DateTime.compare(last_used_at, stale_before) == :lt do
      Repo.update_all(
        from(k in ApiKey,
          where: k.id == ^id and (is_nil(k.last_used_at) or k.last_used_at < ^stale_before)
        ),
        set: [last_used_at: now]
      )
    end

    :ok
  end
end

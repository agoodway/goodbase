defmodule GoodBase.Accounts do
  @moduledoc """
  The Accounts context.
  """

  import Ecto.Query, warn: false
  alias GoodBase.Repo

  alias GoodBase.Accounts.{
    Account,
    AccountUser,
    AdminApiKey,
    Impersonation,
    Lifecycle,
    Scope,
    User,
    UserNotifier,
    UserToken
  }

  alias GoodBase.Audit
  alias GoodBase.Auth
  alias GoodBase.Authorization
  alias GoodBase.Authorization.{AccountPermission, AccountUserRole, Catalog, Role}
  alias GoodBase.Credentials.Token
  alias GoodBase.Notifications
  alias GoodBase.Oauth
  alias GoodBase.Oauth.TokenResource
  alias GoodBase.Plugins.{Projections, Store}
  alias GoodBase.ServiceAccounts.Credentials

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
      emit(:user_registered, %{user: user})
      {:ok, user}
    end
  end

  @doc """
  Returns an `%Ecto.Changeset{}` for password-based user registration.
  """
  @spec change_user_registration(User.t(), map(), keyword()) :: Ecto.Changeset.t()
  def change_user_registration(%User{} = user, attrs \\ %{}, opts \\ []) do
    User.registration_changeset(user, attrs, opts)
  end

  @doc """
  Registers a user with an email address and password.

  Emits `[:goodbase, :accounts, :user_registered]` on success.
  """
  @spec register_user_with_password(map()) :: {:ok, User.t()} | {:error, Ecto.Changeset.t()}
  def register_user_with_password(attrs) do
    with {:ok, user} <- %User{} |> User.registration_changeset(attrs) |> Repo.insert() do
      emit(:user_registered, %{user: user})
      {:ok, user}
    end
  end

  ## Superadmin

  @doc """
  Sets or clears the superadmin flag on a user.

  This is the only writer of the flag. No form changeset casts it, so the first
  superadmin comes from `create_first_superadmin/2`, a console or the seeds.
  Clearing the flag revokes all active admin API keys owned by the user in the
  same transaction, serialized against concurrent key creation on the user row;
  restoring the flag never revives previously revoked keys.
  """
  @spec set_superadmin(User.t(), boolean()) :: {:ok, User.t()} | {:error, Ecto.Changeset.t()}
  def set_superadmin(%User{id: user_id}, superadmin) when is_boolean(superadmin) do
    Repo.transaction(fn ->
      locked_user =
        from(u in User, where: u.id == ^user_id, lock: "FOR UPDATE")
        |> Repo.one!()

      case locked_user |> Ecto.Changeset.change(superadmin: superadmin) |> Repo.update() do
        {:ok, updated} ->
          maybe_revoke_user_admin_keys(user_id, superadmin)
          updated

        {:error, changeset} ->
          Repo.rollback(changeset)
      end
    end)
  end

  defp maybe_revoke_user_admin_keys(_user_id, true), do: :ok

  defp maybe_revoke_user_admin_keys(user_id, false) do
    now = DateTime.utc_now()

    Repo.update_all(
      from(k in AdminApiKey, where: k.admin_user_id == ^user_id and k.status == :active),
      set: [status: :revoked, revoked_at: now, updated_at: now]
    )
  end

  @doc """
  Makes `email` the installation's first superadmin and gives them an account
  named `account_name`, unless they already belong to one.

  For an operator with access to the server. Only promote existing users
  who confirmed their address. Someone else may still be signed in to an
  unconfirmed registration.

  An existing superadmin is returned unchanged. Once a superadmin exists, any
  other email returns `{:error, :superadmin_exists}`.
  """
  @spec create_first_superadmin(String.t(), String.t()) ::
          {:ok, User.t()} | {:error, :superadmin_exists | Ecto.Changeset.t() | term()}
  def create_first_superadmin(email, account_name)
      when is_binary(email) and is_binary(account_name) do
    Repo.transact(fn ->
      Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1,0))", [
        "goodbase:first_superadmin"
      ])

      user = Repo.one(from u in User, where: u.email == ^email, lock: "FOR UPDATE")

      cond do
        match?(%User{superadmin: true}, user) -> {:ok, user}
        Repo.exists?(from u in User, where: u.superadmin) -> {:error, :superadmin_exists}
        match?(%User{confirmed_at: nil}, user) -> {:error, :unconfirmed_user}
        true -> promote_first_superadmin(user, email, account_name)
      end
    end)
  end

  defp promote_first_superadmin(user, email, account_name) do
    with {:ok, user} <- if(user, do: {:ok, user}, else: register_confirmed_user(email)),
         {:ok, user} <- set_superadmin(user, true),
         :ok <- ensure_owned_account(user, account_name) do
      :ok = Audit.log({:system, "release"}, "user.superadmin_granted", {"user", user.id})
      {:ok, user}
    end
  end

  defp register_confirmed_user(email) do
    with {:ok, user} <- register_user(%{email: email}) do
      user |> User.confirm_changeset() |> Repo.update()
    end
  end

  defp ensure_owned_account(user, name) do
    if list_user_accounts(user) == [] do
      with {:ok, _account} <- create_account_with_owner(%{name: name}, user), do: :ok
    else
      :ok
    end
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
    query |> search_users_query(Keyword.get(opts, :limit, 50)) |> Repo.all()
  end

  @doc """
  A page of `search_users/2`, for reading every match.

  `limit:` defaults to 50. Pass `next_cursor` as `after:` for the next page.
  A cursor holds a position in the list, so it still works once its user is
  deleted.
  """
  @spec list_users(String.t(), keyword()) ::
          {:ok,
           %{
             entries: [%{user: User.t(), account_count: non_neg_integer()}],
             next_cursor: String.t() | nil
           }}
          | {:error, :invalid_cursor}
  def list_users(query, opts \\ []) when is_binary(query) do
    limit = Keyword.get(opts, :limit, 50)

    with {:ok, position} <- decode_user_cursor(opts[:after]) do
      {entries, rest} =
        query
        |> search_users_query(limit + 1)
        |> after_user(position)
        |> Repo.all()
        |> Enum.split(limit)

      next_cursor = if rest != [], do: user_cursor(List.last(entries).user)
      {:ok, %{entries: entries, next_cursor: next_cursor}}
    end
  end

  defp user_cursor(%User{id: id, email: email}),
    do: [email, id] |> Jason.encode!() |> Base.url_encode64(padding: false)

  defp decode_user_cursor(nil), do: {:ok, nil}

  defp decode_user_cursor(cursor) do
    with true <- is_binary(cursor),
         {:ok, json} <- Base.url_decode64(cursor, padding: false),
         {:ok, [email, id]} when is_binary(email) <- Jason.decode(json),
         false <- String.contains?(email, <<0>>),
         {:ok, id} <- Ecto.UUID.cast(id) do
      {:ok, {email, id}}
    else
      _ -> {:error, :invalid_cursor}
    end
  end

  defp after_user(query, nil), do: query

  defp after_user(query, {email, id}) do
    from(u in query,
      where:
        fragment(
          "(lower(?), ?) > (lower(?::text), ?)",
          u.email,
          u.id,
          ^email,
          type(^id, Ecto.UUID)
        )
    )
  end

  defp search_users_query(query, limit) do
    pattern = "%" <> String.replace(query, ~r/[\\%_]/, "\\\\\\0") <> "%"

    from(u in User,
      left_join: au in AccountUser,
      on: au.user_id == u.id,
      where: ilike(u.email, ^pattern),
      group_by: u.id,
      order_by: [asc: fragment("lower(?)", u.email), asc: u.id],
      limit: ^limit,
      select: %{user: u, account_count: count(au.id)}
    )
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
        emit(:user_email_updated, %{user_id: user.id})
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

  def update_user_preferences(
        %Scope{service_account: nil, execution: nil, user: %User{} = user} = scope,
        attrs
      )
      when is_map(attrs) do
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

  `account.update_settings` revision 1 measures this call. A changeset error is
  `:invalid` and a permission denial `:rejected`. Other errors are `:failed`.
  """
  @spec update_account_settings(Scope.t(), map()) ::
          {:ok, Account.t()} | {:error, Ecto.Changeset.t() | :unauthorized}
  def update_account_settings(%Scope{} = scope, attrs) when is_map(attrs) do
    GoodBase.Instrumentation.operation(
      scope,
      "account.update_settings",
      [classify: &settings_outcome/1],
      fn -> save_account_settings(scope, attrs) end
    )
  end

  defp settings_outcome({:ok, _}), do: :success
  defp settings_outcome({:error, %Ecto.Changeset{}}), do: :invalid
  defp settings_outcome({:error, :unauthorized}), do: :rejected
  defp settings_outcome({:error, _}), do: :failed

  defp save_account_settings(scope, attrs) do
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

  @doc "Replaces the selected account's metadata under the account management permission."
  @spec update_account_metadata(Scope.t(), Account.t(), map()) ::
          {:ok, Account.t()} | {:error, term()}
  def update_account_metadata(
        %Scope{account: %Account{id: id}} = scope,
        %Account{id: id} = account,
        metadata
      ) do
    Authorization.permission_transaction(scope, "account:manage", account, fn _ ->
      record = Repo.get!(Account, id)

      with {:ok, updated} <- Repo.update(Account.metadata_changeset(record, metadata)) do
        Audit.log(scope, "account.metadata_updated", {"account", id})
        {:ok, updated}
      end
    end)
  end

  def update_account_metadata(_, _, _), do: {:error, :unauthorized}

  @doc "Replaces the signed-in user's metadata, without auditing its contents."
  @spec update_user_metadata(Scope.t(), map()) :: {:ok, User.t()} | {:error, term()}
  def update_user_metadata(
        %Scope{service_account: nil, execution: nil, impersonator: nil, user: %User{id: id}} =
          scope,
        metadata
      ) do
    Repo.transact(fn ->
      with {:ok, updated} <- Repo.update(User.metadata_changeset(Repo.get!(User, id), metadata)) do
        Audit.log(scope, "user.metadata_updated", {"user", id})
        {:ok, updated}
      end
    end)
  end

  def update_user_metadata(_, _), do: {:error, :unauthorized}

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

  3. The user has not confirmed their email and has an unconfirmed password set
     (for example, after switching from password-only registration without
     confirmation back to magic-link login). In this case, confirming via magic
     link proves inbox ownership, so the user is confirmed, the unconfirmed
     password is cleared, and all existing tokens/sessions are revoked.
  """
  @spec login_user_by_magic_link(String.t()) ::
          {:ok, {User.t(), [UserToken.t()]}} | {:error, :not_found}
  def login_user_by_magic_link(token) do
    with {:ok, query} <- UserToken.verify_magic_link_token_query(token) do
      case Repo.one(query) do
        {%User{confirmed_at: nil, hashed_password: hash} = user, _token} when not is_nil(hash) ->
          user
          |> User.confirm_and_clear_password_changeset()
          |> update_user_and_delete_all_tokens()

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
    else
      :error -> {:error, :not_found}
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
  Creates a one-time link that signs `user` in without sending an email, for an
  operator to hand over.

  It is a login link, or a password reset link when only password login is
  enabled. Returns `{:error, :no_email_login}` when both are disabled.
  """
  @spec create_sign_in_link(User.t(), String.t()) ::
          {:ok, String.t()} | {:error, :no_email_login}
  def create_sign_in_link(%User{} = user, base_url) when is_binary(base_url) do
    cond do
      Auth.magic_link_enabled?() ->
        {:ok, sign_in_link(user, "login", base_url, "log-in")}

      Auth.password_enabled?() ->
        {:ok, sign_in_link(user, "reset_password", base_url, "reset-password")}

      true ->
        {:error, :no_email_login}
    end
  end

  defp sign_in_link(user, context, base_url, page) do
    {encoded_token, user_token} = UserToken.build_email_token(user, context)
    Repo.insert!(user_token)
    "#{base_url}/users/#{page}/#{encoded_token}"
  end

  @doc """
  Delivers non-login email confirmation instructions (`"confirm"` token) to the
  given user.
  """
  @spec deliver_email_confirmation_instructions(User.t(), (String.t() -> String.t())) ::
          {:ok, Swoosh.Email.t()} | {:error, term()}
  def deliver_email_confirmation_instructions(%User{} = user, confirm_url_fun)
      when is_function(confirm_url_fun, 1) do
    {encoded_token, user_token} = UserToken.build_email_token(user, "confirm")
    Repo.insert!(user_token)
    UserNotifier.deliver_email_confirmation_instructions(user, confirm_url_fun.(encoded_token))
  end

  @doc """
  Looks up the unconfirmed user for an email confirmation token, or `nil` when
  the token is invalid, expired, or the user is already confirmed.
  """
  @spec get_user_by_email_confirmation_token(String.t()) :: User.t() | nil
  def get_user_by_email_confirmation_token(token) when is_binary(token) do
    with {:ok, query} <- UserToken.verify_email_confirmation_token_query(token),
         {%User{} = user, _token} <- Repo.one(query) do
      user
    else
      _ -> nil
    end
  end

  def get_user_by_email_confirmation_token(_token), do: nil

  @doc """
  Confirms a user's email address using a `"confirm"` token and deletes all
  outstanding `"confirm"` tokens for that user. Does not create or revoke
  sessions.
  """
  @spec confirm_user_by_token(String.t()) :: {:ok, User.t()} | {:error, :not_found}
  def confirm_user_by_token(token) when is_binary(token) do
    with {:ok, query} <- UserToken.verify_email_confirmation_token_query(token) do
      confirm_user_in_transaction(query)
    else
      :error -> {:error, :not_found}
    end
  end

  def confirm_user_by_token(_token), do: {:error, :not_found}

  defp confirm_user_in_transaction(query) do
    Repo.transact(fn ->
      with {%User{} = user, _token} <- Repo.one(query),
           {:ok, confirmed_user} <- Repo.update(User.confirm_changeset(user)) do
        Repo.delete_all(from(UserToken, where: [user_id: ^user.id, context: "confirm"]))
        emit(:user_confirmed, %{user_id: confirmed_user.id})
        {:ok, confirmed_user}
      else
        nil -> {:error, :not_found}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  @doc """
  Delivers password reset instructions (`"reset_password"` token, 60-minute
  expiry) to the given user.
  """
  @spec deliver_user_reset_password_instructions(User.t(), (String.t() -> String.t())) ::
          {:ok, Swoosh.Email.t()} | {:error, term()}
  def deliver_user_reset_password_instructions(%User{} = user, reset_password_url_fun)
      when is_function(reset_password_url_fun, 1) do
    {encoded_token, user_token} = UserToken.build_email_token(user, "reset_password")
    Repo.insert!(user_token)
    UserNotifier.deliver_reset_password_instructions(user, reset_password_url_fun.(encoded_token))
  end

  @doc """
  Looks up the user for a `"reset_password"` (60-minute) or `"set_password"`
  (7-day) token, or returns `nil` when invalid or expired.
  """
  @spec get_user_by_reset_password_token(String.t()) :: User.t() | nil
  def get_user_by_reset_password_token(token) when is_binary(token) do
    with {:ok, query} <- UserToken.verify_reset_password_token_query(token),
         %User{} = user <- Repo.one(query) do
      user
    else
      _ -> nil
    end
  end

  def get_user_by_reset_password_token(_token), do: nil

  @doc """
  Resets a user's password, confirms their email if unconfirmed, revokes all
  existing tokens and sessions, and writes an audit event.
  """
  @spec reset_user_password(User.t(), map()) ::
          {:ok, {User.t(), [UserToken.t()]}} | {:error, Ecto.Changeset.t()}
  def reset_user_password(%User{} = user, attrs) do
    changeset =
      user
      |> User.password_changeset(attrs)
      |> maybe_confirm_changeset(user)

    update_user_and_delete_all_tokens(changeset, :reset)
  end

  defp maybe_confirm_changeset(changeset, %User{confirmed_at: nil}) do
    Ecto.Changeset.put_change(changeset, :confirmed_at, NaiveDateTime.utc_now(:second))
  end

  defp maybe_confirm_changeset(changeset, _user), do: changeset

  @doc """
  Deletes the signed token with the given context.
  """
  def delete_user_session_token(token) do
    Repo.delete_all(from(UserToken, where: [token: ^token, context: "session"]))
    :ok
  end

  ## Token helper

  defp update_user_and_delete_all_tokens(changeset, action \\ :update) do
    Repo.transact(fn ->
      with {:ok, user} <- Repo.update(changeset) do
        tokens_to_expire = Repo.all_by(UserToken, user_id: user.id)
        token_ids = Enum.map(tokens_to_expire, & &1.id)

        :ok = Impersonation.end_for_tokens(token_ids, :logged_out)
        Repo.delete_all(from(t in UserToken, where: t.id in ^token_ids))

        record_credential_updates(user, changeset, action)
        {:ok, {user, tokens_to_expire}}
      end
    end)
  end

  defp record_credential_updates(user, changeset, action) do
    if action == :reset,
      do: Audit.log(Scope.for_user(user), "user.password_reset", {"user", user.id})

    if Ecto.Changeset.changed?(changeset, :confirmed_at),
      do: emit(:user_confirmed, %{user_id: user.id})

    if is_binary(Ecto.Changeset.get_change(changeset, :hashed_password)),
      do: emit(:user_password_updated, %{user_id: user.id})
  end

  ## Accounts

  @doc """
  Lists the active accounts the user can access, sorted by account name.
  """
  @spec list_user_accounts(User.t()) :: [Account.t()]
  def list_user_accounts(%User{} = user) do
    AccountUser
    |> where([au], au.user_id == ^user.id and is_nil(au.locked_at))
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
  Lists accounts for the superadmin console, ordered by name.

  Returns `%{account, member_count, allowed_permission_count}` maps. For
  accounts in `:custom` mode, `allowed_permission_count` counts only stored
  permissions that are still in the current catalog; for `:all` mode it equals
  the catalog size.

  ## Options

    * `:query` - case-insensitive substring matched against name or slug
    * `:status` - `:active` or `:suspended`
    * `:permission_mode` - `:all` or `:custom`
    * `:limit` - maximum rows to return (default 50)
  """
  @spec list_accounts_admin(keyword()) :: [
          %{
            account: Account.t(),
            member_count: non_neg_integer(),
            allowed_permission_count: non_neg_integer()
          }
        ]
  def list_accounts_admin(opts \\ []) do
    catalog_names = Catalog.names() |> MapSet.to_list()
    catalog_count = length(catalog_names)

    accounts =
      Account
      |> filter_admin_account_query(Keyword.get(opts, :query))
      |> filter_admin_account_status(Keyword.get(opts, :status))
      |> filter_admin_account_permission_mode(Keyword.get(opts, :permission_mode))
      |> order_by([a], asc: fragment("lower(?)", a.name), asc: a.id)
      |> limit(^Keyword.get(opts, :limit, 50))
      |> Repo.all()

    case accounts do
      [] -> []
      accounts -> attach_admin_account_counts(accounts, catalog_names, catalog_count)
    end
  end

  defp attach_admin_account_counts(accounts, catalog_names, catalog_count) do
    account_ids = Enum.map(accounts, & &1.id)
    custom_ids = for a <- accounts, a.permission_mode == :custom, do: a.id

    member_counts = admin_member_counts(account_ids)
    custom_counts = admin_custom_permission_counts(custom_ids, catalog_names)

    Enum.map(accounts, fn account ->
      allowed_count =
        if account.permission_mode == :all,
          do: catalog_count,
          else: Map.get(custom_counts, account.id, 0)

      %{
        account: account,
        member_count: Map.get(member_counts, account.id, 0),
        allowed_permission_count: allowed_count
      }
    end)
  end

  defp admin_member_counts(account_ids) do
    from(au in AccountUser,
      where: au.account_id in ^account_ids,
      group_by: au.account_id,
      select: {au.account_id, count(au.id)}
    )
    |> Repo.all()
    |> Map.new()
  end

  defp admin_custom_permission_counts([], _catalog_names), do: %{}

  defp admin_custom_permission_counts(custom_ids, catalog_names) do
    from(ap in AccountPermission,
      where: ap.account_id in ^custom_ids and ap.permission in ^catalog_names,
      group_by: ap.account_id,
      select: {ap.account_id, count(ap.id)}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  Gets one account with summary counts for the superadmin configuration page.
  A malformed or unknown id returns `{:error, :not_found}`.
  """
  @spec get_account_admin(term()) ::
          {:ok,
           %{
             account: Account.t(),
             member_count: non_neg_integer(),
             role_count: non_neg_integer()
           }}
          | {:error, :not_found}
  def get_account_admin(id) when is_binary(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Account{} = account <- Repo.get(Account, uuid) do
      member_count =
        Repo.aggregate(from(au in AccountUser, where: au.account_id == ^uuid), :count)

      role_count =
        Repo.aggregate(from(r in Role, where: r.account_id == ^uuid), :count)

      {:ok, %{account: account, member_count: member_count, role_count: role_count}}
    else
      _ -> {:error, :not_found}
    end
  end

  def get_account_admin(_id), do: {:error, :not_found}

  @doc """
  Sets an account's status (`:active` or `:suspended`).

  Unguarded: for user-app billing/lifecycle hooks, seeds, and tests. For
  superadmin UI actions, use `update_account_status/3`.

  Locks the account row `FOR NO KEY UPDATE`, records `account.suspended` or
  `account.reactivated` in the audit log when `:scope` is passed and the
  status changes, and broadcasts `{:permissions_changed, account.id}` after
  commit so open sessions lose access immediately on suspension.

  Suspending also stops the account's service accounts: their API keys pause
  until the account is active again, and their OAuth tokens are revoked.
  """
  @spec set_account_status(Account.t(), :active | :suspended, keyword()) ::
          {:ok, Account.t()} | {:error, term()}
  def set_account_status(account, status, opts \\ [])

  def set_account_status(%Account{} = account, status, opts)
      when status in [:active, :suspended] do
    scope = Keyword.get(opts, :scope)

    with {:ok, {updated, changed?}} <- persist_account_status(account.id, status, scope) do
      if changed?, do: Authorization.broadcast_permissions_changed(updated.id)
      {:ok, updated}
    end
  end

  def set_account_status(%Account{}, _status, _opts), do: {:error, :invalid_status}

  @doc """
  Superadmin-guarded wrapper around `set_account_status/3`.

  Re-verifies superadmin status from the database, records an audit log entry,
  and broadcasts `{:permissions_changed, account_id}` on commit.
  """
  @spec update_account_status(Scope.t() | nil, term(), :active | :suspended) ::
          {:ok, Account.t()} | {:error, term()}
  def update_account_status(scope, account_id, status) do
    with :ok <- guard_account_superadmin(scope),
         {:ok, uuid} <- cast_account_uuid(account_id),
         %Account{} = account <- Repo.get(Account, uuid) || {:error, :not_found} do
      set_account_status(account, status, scope: scope)
    end
  end

  defp persist_account_status(account_id, status, scope) do
    Repo.transaction(fn ->
      case Repo.one(from a in Account, where: a.id == ^account_id, lock: "FOR NO KEY UPDATE") do
        nil ->
          Repo.rollback(:not_found)

        %Account{status: ^status} = locked ->
          {locked, false}

        %Account{status: prev_status} = locked ->
          guard_lifecycle!(
            Lifecycle.run_hooks(:before_set_account_status, [scope, locked, status])
          )

          {:ok, updated} = locked |> Ecto.Changeset.change(status: status) |> Repo.update()
          stop_service_tokens(status, account_id)
          maybe_audit_account_status(scope, updated, prev_status, status)

          emit(:account_status_changed, %{
            account_id: account_id,
            previous_status: prev_status,
            status: status
          })

          {updated, true}
      end
    end)
  end

  defp stop_service_tokens(:suspended, account_id) do
    account_id
    |> Credentials.oauth_client_ids()
    |> Credentials.invalidate_oauth_tokens_for_clients()
  end

  defp stop_service_tokens(_status, _account_id), do: :ok

  defp maybe_audit_account_status(nil, _account, _prev, _next), do: :ok

  defp maybe_audit_account_status(
         %Scope{} = scope,
         %Account{} = account,
         prev_status,
         next_status
       ) do
    action = if next_status == :suspended, do: "account.suspended", else: "account.reactivated"

    Audit.log(%{scope | account: account}, action, {"account", account.id},
      metadata: %{
        "previous_status" => Atom.to_string(prev_status),
        "status" => Atom.to_string(next_status)
      }
    )
  end

  defp guard_account_superadmin(%Scope{
         service_account: nil,
         service_credential: nil,
         execution: nil,
         impersonator: nil,
         user: %User{superadmin: true} = user
       }) do
    case superadmin_authority(user) do
      :ok -> :ok
      {:error, :forbidden} -> {:error, :unauthorized}
    end
  end

  defp guard_account_superadmin(_scope), do: {:error, :unauthorized}

  defp cast_account_uuid(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :not_found}
    end
  end

  defp cast_account_uuid(_id), do: {:error, :not_found}

  defp filter_admin_account_query(query, text) when is_binary(text) and text != "" do
    pattern = "%" <> String.replace(text, ~r/[\\%_]/, "\\\\\\0") <> "%"
    where(query, [a], ilike(a.name, ^pattern) or ilike(a.slug, ^pattern))
  end

  defp filter_admin_account_query(query, _text), do: query

  defp filter_admin_account_status(query, status) when status in [:active, :suspended],
    do: where(query, [a], a.status == ^status)

  defp filter_admin_account_status(query, _status), do: query

  defp filter_admin_account_permission_mode(query, mode) when mode in [:all, :custom],
    do: where(query, [a], a.permission_mode == ^mode)

  defp filter_admin_account_permission_mode(query, _mode), do: query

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
  Creates an account and seeds its built-in and configured template roles in
  one transaction. Lifecycle hooks may veto the creation.
  """
  @spec create_account(map()) :: {:ok, Account.t()} | {:error, term()}
  def create_account(attrs \\ %{}) do
    create_with_roles(attrs, nil)
  end

  @doc """
  Creates an account like `create_account/1` and adds the user as a member
  holding the Owner role.
  """
  @spec create_account_with_owner(map(), User.t()) ::
          {:ok, Account.t()} | {:error, term()}
  def create_account_with_owner(attrs, %User{} = user) do
    create_with_roles(attrs, user)
  end

  defp create_with_roles(attrs, user) do
    Repo.transact(fn ->
      :ok = Store.installation_lock()

      with :ok <- Lifecycle.run_hooks(:before_create_account, [attrs, user]),
           {:ok, account} <- %Account{} |> Account.changeset(attrs) |> Repo.insert(),
           :ok <- Projections.provision(account.id),
           {:ok, [owner | _]} <- Authorization.seed_roles(account),
           :ok <- assign_owner(user, account, owner),
           :ok <- Lifecycle.run_hooks(:after_create_account, [account, user, []]) do
        emit(:account_created, %{account_id: account.id, owner_id: user && user.id})
        {:ok, account}
      end
    end)
  end

  defp assign_owner(nil, _, _), do: :ok

  defp assign_owner(user, account, owner) do
    with {:ok, member} <- create_account_user(%{user_id: user.id, account_id: account.id}) do
      Authorization.assign_initial_roles(member, [owner])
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
    * `:status` - `:active` (unlocked) or `:locked`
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

      {:status, :active}, query ->
        where(query, [au], is_nil(au.locked_at))

      {:status, :locked}, query ->
        where(query, [au], not is_nil(au.locked_at))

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

  `members.invite` revision 1 measures this call, before email delivery or
  an outer transaction's commit. Validation and foreign roles are `:invalid`,
  permission denials `:rejected`, and lifecycle vetoes `:unknown`. Other
  errors are `:failed`. A returned membership is `:success`.
  """
  @spec invite_user_to_account(Scope.t(), String.t(), [String.t()]) ::
          {:ok, AccountUser.t()} | {:error, term()}
  def invite_user_to_account(%Scope{} = scope, email, role_ids)
      when is_binary(email) and is_list(role_ids) do
    GoodBase.Instrumentation.operation(
      scope,
      "members.invite",
      [classify: &invite_outcome/1],
      fn ->
        invite_member(scope, email, role_ids)
      end
    )
    |> case do
      {:error, {:invitation_hook, reason}} -> {:error, reason}
      result -> result
    end
  end

  defp invite_outcome({:ok, _}), do: :success
  defp invite_outcome({:error, :unauthorized}), do: :rejected
  defp invite_outcome({:error, :not_found}), do: :invalid
  defp invite_outcome({:error, %Ecto.Changeset{}}), do: :invalid
  defp invite_outcome({:error, {:invitation_hook, _}}), do: :unknown
  defp invite_outcome({:error, _}), do: :failed

  defp invite_member(scope, email, role_ids) do
    Authorization.change_permissions(scope, "members:invite", fn resolved ->
      with {:ok, roles} <- invite_roles(scope, resolved, role_ids),
           {:ok, invitation} <- check_invitation(scope, resolved, email, role_ids),
           {:ok, user} <- find_or_register_user(email),
           {:ok, account_user} <-
             create_account_user(%{account_id: scope.account.id, user_id: user.id}) do
        finish_invitation(scope, account_user, user, roles, invitation)
      end
    end)
  end

  defp check_invitation(scope, resolved, email, role_ids) do
    args = [scope, email, [role_ids: role_ids]]
    Lifecycle.check_invitation(Map.merge(scope, resolved), args, &{:invitation_hook, &1})
  end

  defp finish_invitation(scope, account_user, user, roles, invitation) do
    :ok = Authorization.assign_initial_roles(account_user, roles)
    notify_member_added(scope, account_user, user)

    :ok =
      Audit.log(scope, "member.invited", {"account_user", account_user.id},
        metadata: %{"user_id" => user.id, "role_ids" => Enum.map(roles, & &1.id)}
      )

    with :ok <- Lifecycle.Invitation.emit(invitation, account_user) do
      emit(:member_invited, member_metadata(account_user))
      {:ok, %{account_user | user: user}}
    end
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

  defp invite_roles(_scope, _resolved, []), do: {:ok, []}

  defp invite_roles(scope, resolved, role_ids) do
    if Authorization.can?(Map.merge(scope, resolved), "members:assign_roles"),
      do: Authorization.fetch_assignable_roles(resolved, scope.account.id, role_ids),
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

  `members.remove` revision 1 measures this call, before an outer
  transaction's commit. A malformed, unknown or foreign id, removing yourself
  and the last Owner holder are `:invalid`, permission denials `:rejected`,
  and lifecycle vetoes `:unknown`. Other errors are `:failed`. A removed
  membership is `:success`.
  """
  @spec delete_account_member(Scope.t(), String.t()) ::
          :ok | {:error, term()}
  def delete_account_member(%Scope{} = scope, account_user_id) do
    GoodBase.Instrumentation.operation(
      scope,
      "members.remove",
      [classify: &remove_outcome/1],
      fn -> remove_member(scope, account_user_id) end
    )
    |> case do
      {:ok, {deleted, pages}} ->
        GoodBase.Views.broadcast_personal(deleted.account_id, deleted.user_id, pages)

      {:error, {:member_hook, reason}} ->
        {:error, reason}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp remove_outcome({:ok, _}), do: :success
  defp remove_outcome({:error, :unauthorized}), do: :rejected

  defp remove_outcome({:error, reason}) when reason in [:not_found, :self, :last_owner],
    do: :invalid

  defp remove_outcome({:error, {:member_hook, _}}), do: :unknown
  defp remove_outcome({:error, _}), do: :failed

  defp remove_member(scope, account_user_id) do
    Authorization.change_permissions(scope, "members:remove", fn resolved ->
      with {:ok, target} <- Authorization.lock_member(scope, account_user_id),
           :ok <- guard_not_self(scope, target),
           :ok <- Authorization.guard_member_change(resolved, target),
           :ok <- guard_owner_leaving(scope, target) do
        delete_member(scope, Map.merge(scope, resolved), target)
      end
    end)
  end

  # Returns the page types whose personal views went with the member, to broadcast once committed.
  defp delete_member(scope, locked_scope, target) do
    guard_lifecycle!(member_hooks(:before_delete_member, scope, locked_scope, target))

    :ok = GoodBase.Notifications.delete_member_data(target.account_id, target.user_id)
    {:ok, pages} = GoodBase.Views.delete_personal_views(target.account_id, target.user_id)

    :ok =
      Audit.log(scope, "member.removed", {"account_user", target.id},
        metadata: %{"user_id" => target.user_id}
      )

    with :ok <- member_hooks(:after_delete_member, scope, locked_scope, target),
         {:ok, deleted} <- Repo.delete(target),
         :ok <- Lifecycle.MemberEvents.emit(locked_scope, deleted, :removed) do
      emit(:member_removed, member_metadata(deleted))
      {:ok, {deleted, pages}}
    end
  end

  # Tags vetoes so `remove_outcome/1` can tell them from hook runtime failures.
  defp member_hooks(callback, scope, locked_scope, target) do
    case Lifecycle.run_member_hooks(callback, scope, locked_scope, target) do
      {:error, %GoodBase.Hooks.Error{}} = error -> error
      {:error, reason} -> {:error, {:member_hook, reason}}
      :ok -> :ok
    end
  end

  defp guard_not_self(scope, target),
    do: if(target.user_id == scope.user.id, do: {:error, :self}, else: :ok)

  defp guard_owner_leaving(scope, target) do
    if Enum.any?(target.roles, &Role.owner?/1),
      do: Authorization.guard_last_owner(scope.account.id, target.id),
      else: :ok
  end

  @doc "Locks a membership and revokes its account OAuth credentials."
  @spec lock_account_member(Scope.t(), String.t()) ::
          {:ok, AccountUser.t()} | {:error, term()}
  def lock_account_member(scope, id), do: set_member_lock(scope, id, true)

  @doc "Unlocks a membership without restoring revoked OAuth credentials."
  @spec unlock_account_member(Scope.t(), String.t()) ::
          {:ok, AccountUser.t()} | {:error, term()}
  def unlock_account_member(scope, id), do: set_member_lock(scope, id, false)

  defp set_member_lock(%Scope{impersonator: nil} = scope, id, lock?) do
    Authorization.change_permissions(scope, "members:lock", fn resolved ->
      with {:ok, target} <- Authorization.lock_member(scope, id),
           :ok <- guard_not_self(scope, target),
           :ok <- Authorization.guard_member_change(resolved, target),
           false <- Enum.any?(target.roles, &Role.owner?/1) do
        update_member_lock(scope, Map.merge(scope, resolved), target, lock?)
      else
        true -> {:error, :unauthorized}
        error -> error
      end
    end)
  end

  defp set_member_lock(_scope, _id, _lock?), do: {:error, :unauthorized}

  defp update_member_lock(
         _scope,
         _locked_scope,
         %AccountUser{locked_at: locked_at} = target,
         lock?
       )
       when lock? == not is_nil(locked_at),
       do: {:ok, target}

  defp update_member_lock(scope, locked_scope, target, lock?) do
    if not lock? do
      guard_lifecycle!(
        Lifecycle.run_member_hooks(:before_unlock_member, scope, locked_scope, target)
      )
    end

    locked_at = if lock?, do: DateTime.utc_now()

    with {:ok, member} <- target |> Ecto.Changeset.change(locked_at: locked_at) |> Repo.update() do
      {action, metadata} =
        if lock? do
          :ok = Impersonation.end_for_account_member(member)

          revoked =
            TokenResource.delete_for_subject(
              member.user_id,
              Oauth.account_mcp_url(locked_scope.account.slug)
            )

          {"member.locked", %{"oauth_credentials_revoked" => revoked}}
        else
          {"member.unlocked", %{}}
        end

      :ok =
        Audit.log(locked_scope, action, {"account_user", member.id},
          metadata: Map.put(metadata, "user_id", member.user_id)
        )

      guard_lifecycle!(
        Lifecycle.MemberEvents.emit(locked_scope, member, if(lock?, do: :locked, else: :unlocked))
      )

      emit(if(lock?, do: :member_locked, else: :member_unlocked), member_metadata(member))
      {:ok, member}
    end
  end

  @doc """
  Emails a member that they were added to the account. `dashboard_url` is
  the account's address, built by the caller.

  ## Options

    * `:set_password_url` - A 1-arity function turning a raw `"set_password"`
      token into a URL (e.g. `&url(~p"/users/reset-password/\#{&1}")`). When
      supplied for a passwordless user while magic-link login is disabled and
      password login is enabled, a 7-day `"set_password"` token is created and
      included in the email.
  """
  @spec deliver_account_user_added_notification(
          AccountUser.t(),
          Account.t(),
          String.t(),
          keyword()
        ) :: {:ok, Swoosh.Email.t()} | {:error, term()}
  def deliver_account_user_added_notification(
        %AccountUser{user: %User{} = user},
        %Account{} = account,
        dashboard_url,
        opts \\ []
      )
      when is_binary(dashboard_url) and is_list(opts) do
    magic_link_enabled = Auth.magic_link_enabled?()

    set_password_url =
      if is_nil(user.hashed_password) and not magic_link_enabled and Auth.password_enabled?() do
        case Keyword.get(opts, :set_password_url) do
          url_fun when is_function(url_fun, 1) ->
            {encoded_token, user_token} = UserToken.build_email_token(user, "set_password")
            Repo.insert!(user_token)
            url_fun.(encoded_token)

          _ ->
            nil
        end
      end

    UserNotifier.deliver_account_user_added_notification(user, account, dashboard_url,
      set_password_url: set_password_url,
      magic_link_enabled: magic_link_enabled
    )
  end

  ## Admin API keys

  @doc """
  Creates an admin API key owned by the superadmin in `scope` and returns it
  with its token, which cannot be read again.

  `attrs` takes `name`, `scopes`, `expires_at` and `cross_account`. The expiry
  defaults to `AdminApiKey.default_expiry_days/0` days from now; an explicit
  `nil` or past time fails validation. Refuses impersonation, and rechecks the
  stored superadmin flag under a lock, so a demotion at the same time cannot
  leave a working key behind.
  """
  @spec create_admin_key(Scope.t() | nil, map()) ::
          {:ok, {AdminApiKey.t(), String.t()}} | {:error, :unauthorized | Ecto.Changeset.t()}
  def create_admin_key(scope, attrs) when is_map(attrs) do
    token = Token.generate(AdminApiKey.prefix())

    admin_key_transaction(scope, fn user ->
      changeset =
        AdminApiKey.changeset(
          %AdminApiKey{
            admin_user_id: user.id,
            token_prefix: Token.shown(token),
            token_hash: Token.hash(token)
          },
          default_admin_expiry(attrs, AdminApiKey.default_expiry_days())
        )

      with {:ok, key} <- Repo.insert(changeset) do
        Audit.log(scope, "admin_api_key.created", {"admin_api_key", key.id},
          metadata: %{
            "name" => key.name,
            "scopes" => key.scopes,
            "cross_account" => key.cross_account,
            "expires_at" => DateTime.to_iso8601(key.expires_at)
          }
        )

        emit(:admin_api_key_created, %{api_key_id: key.id, user_id: user.id})
        {:ok, {key, token}}
      end
    end)
  end

  @doc """
  Lists the superadmin's own admin API keys, newest first, with revoked and
  expired ones. Returns `[]` for anyone else.
  """
  @spec list_admin_keys(Scope.t() | nil) :: [AdminApiKey.t()]
  def list_admin_keys(scope) do
    case admin_key_owner(scope) do
      {:ok, user_id} ->
        Repo.all(from k in owned_admin_keys(user_id), order_by: [desc: k.inserted_at, desc: k.id])

      _ ->
        []
    end
  end

  @doc "Fetches one of the superadmin's own admin API keys."
  @spec get_admin_key(Scope.t() | nil, term()) ::
          {:ok, AdminApiKey.t()} | {:error, :unauthorized | :not_found}
  def get_admin_key(scope, id) do
    with {:ok, user_id} <- admin_key_owner(scope),
         {:ok, uuid} <- cast_uuid(id),
         %AdminApiKey{} = key <-
           Repo.one(from k in owned_admin_keys(user_id), where: k.id == ^uuid) do
      {:ok, key}
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  defp owned_admin_keys(user_id) do
    from k in AdminApiKey,
      join: u in assoc(k, :admin_user),
      where: k.admin_user_id == ^user_id and u.superadmin
  end

  @doc """
  Revokes one of the superadmin's own admin API keys, given the key or its id.
  Waits for a write the key already authorized. Revoking a revoked key returns
  it unchanged.
  """
  @spec revoke_admin_key(Scope.t() | nil, AdminApiKey.t() | term()) ::
          {:ok, AdminApiKey.t()} | {:error, :unauthorized | :not_found}
  def revoke_admin_key(scope, %AdminApiKey{id: id}), do: revoke_admin_key(scope, id)

  def revoke_admin_key(scope, id) do
    admin_key_transaction(scope, fn user ->
      with {:ok, uuid} <- cast_uuid(id),
           %AdminApiKey{} = key <-
             Repo.one(
               from k in AdminApiKey,
                 where: k.id == ^uuid and k.admin_user_id == ^user.id,
                 lock: "FOR UPDATE"
             ) do
        revoke_locked_admin_key(scope, key)
      else
        _ -> {:error, :not_found}
      end
    end)
  end

  defp revoke_locked_admin_key(_scope, %{status: :revoked} = key), do: {:ok, key}

  defp revoke_locked_admin_key(scope, key) do
    with {:ok, revoked} <-
           key
           |> Ecto.Changeset.change(status: :revoked, revoked_at: DateTime.utc_now())
           |> Repo.update() do
      Audit.log(scope, "admin_api_key.revoked", {"admin_api_key", key.id},
        metadata: %{"name" => key.name, "cross_account" => key.cross_account}
      )

      emit(:admin_api_key_revoked, %{api_key_id: key.id, user_id: key.admin_user_id})
      {:ok, revoked}
    end
  end

  defp admin_key_transaction(scope, fun) do
    with {:ok, user_id} <- admin_key_actor(scope) do
      Repo.transact(fn -> run_as_superadmin(user_id, fun) end)
    end
  end

  defp run_as_superadmin(user_id, fun) do
    with {:ok, user} <- lock_superadmin_user(user_id), do: fun.(user)
  end

  defp lock_superadmin_user(user_id) do
    case Repo.one(
           from u in User,
             where: u.id == ^user_id and u.superadmin == true and not is_nil(u.confirmed_at),
             lock: "FOR SHARE"
         ) do
      %User{} = user -> {:ok, user}
      nil -> {:error, :unauthorized}
    end
  end

  defp cast_uuid(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :not_found}
    end
  end

  defp cast_uuid(_id), do: {:error, :not_found}

  defp default_admin_expiry(attrs, days) do
    if Map.has_key?(attrs, :expires_at) or Map.has_key?(attrs, "expires_at") do
      attrs
    else
      default = DateTime.add(DateTime.utc_now(:second), days, :day)

      if Enum.any?(Map.keys(attrs), &is_binary/1),
        do: Map.put(attrs, "expires_at", default),
        else: Map.put(attrs, :expires_at, default)
    end
  end

  defp admin_key_owner(scope) do
    with {:ok, _} = owner <- admin_key_actor(scope) do
      if Scope.superadmin?(scope), do: owner, else: {:error, :unauthorized}
    end
  end

  defp admin_key_actor(%Scope{
         service_account: nil,
         service_credential: nil,
         execution: nil,
         impersonator: nil,
         admin_api_key: nil,
         user: %User{id: id}
       }),
       do: {:ok, id}

  defp admin_key_actor(_), do: {:error, :unauthorized}

  @doc """
  Finds the live admin API key for a token, with its owner loaded as
  `admin_user`. The owner must still be a confirmed superadmin.
  """
  @spec verify_admin_key(term()) ::
          {:ok, AdminApiKey.t()}
          | {:error, :invalid_token | :token_revoked | :token_expired | :user_unconfirmed}
  def verify_admin_key(token) do
    with true <- AdminApiKey.token_format?(token),
         %AdminApiKey{admin_user: user} = key <-
           Repo.one(
             from k in AdminApiKey,
               join: u in assoc(k, :admin_user),
               where: k.token_hash == ^Token.hash(token),
               preload: [admin_user: u]
           ) do
      cond do
        key.status != :active -> {:error, :token_revoked}
        not DateTime.after?(key.expires_at, DateTime.utc_now()) -> {:error, :token_expired}
        not user.superadmin -> {:error, :invalid_token}
        is_nil(user.confirmed_at) -> {:error, :user_unconfirmed}
        true -> {:ok, key}
      end
    else
      _ -> {:error, :invalid_token}
    end
  end

  @doc "Records that an admin API key was just used, at most once a minute."
  @spec touch_admin_key(AdminApiKey.t()) :: :ok
  def touch_admin_key(%AdminApiKey{id: id, last_used_at: last_used_at}) do
    now = DateTime.utc_now()
    stale = DateTime.add(now, -60)

    if is_nil(last_used_at) or DateTime.before?(last_used_at, stale) do
      Repo.update_all(
        from(k in AdminApiKey,
          where: k.id == ^id and (is_nil(k.last_used_at) or k.last_used_at < ^stale)
        ),
        set: [last_used_at: now]
      )
    end

    :ok
  end

  @doc "Deletes a tenant as its owner or an installation administrator."
  @spec delete_account(Scope.t(), Account.t()) :: {:ok, Account.t()} | {:error, term()}
  def delete_account(
        %Scope{
          service_account: nil,
          service_credential: nil,
          execution: nil,
          impersonator: nil,
          admin_api_key: nil,
          user: %User{}
        } = scope,
        %Account{id: id}
      ) do
    Repo.transact(fn ->
      with %Account{} = account <-
             Repo.one(from a in Account, where: a.id == ^id, lock: "FOR UPDATE") ||
               {:error, :not_found},
           :ok <- account_delete_access(scope, account),
           :ok <- Lifecycle.run_hooks(:before_delete_account, [scope, account]),
           {:ok, _} <- Credentials.cleanup_account_oauth_clients(id),
           {:ok, deleted} <- Repo.delete(account),
           :ok <- Lifecycle.run_hooks(:after_delete_account, [scope, deleted]) do
        Audit.log(%{scope | account: account}, "account.deleted", {"account", id})
        emit(:account_deleted, %{account_id: id})
        {:ok, deleted}
      end
    end)
  end

  def delete_account(_, _), do: {:error, :unauthorized}

  defp account_delete_access(
         %Scope{service_account: nil, execution: nil, user: %User{superadmin: true, id: id}},
         _
       ) do
    with {:ok, _} <- lock_superadmin_user(id), do: :ok
  end

  defp account_delete_access(
         %Scope{account: %Account{id: id}} = scope,
         %Account{id: id} = account
       ) do
    case Authorization.authorize(scope, "account:manage", account) do
      {:ok, %{owner?: true}} -> :ok
      _ -> {:error, :unauthorized}
    end
  end

  defp account_delete_access(_, _), do: {:error, :unauthorized}

  @doc "Deletes the current user or a superadmin's target, preserving account ownership."
  @spec delete_user(Scope.t(), User.t()) :: {:ok, User.t()} | {:error, term()}
  def delete_user(
        %Scope{
          service_account: nil,
          service_credential: nil,
          execution: nil,
          impersonator: nil,
          admin_api_key: nil,
          user: %User{}
        } = scope,
        %User{
          id: id
        }
      ) do
    Repo.transact(fn ->
      with :ok <- user_delete_access(scope.user, id),
           %User{} = user <-
             Repo.one(from u in User, where: u.id == ^id, lock: "FOR UPDATE") ||
               {:error, :not_found},
           :ok <- guard_owned_accounts(id),
           :ok <- Lifecycle.run_hooks(:before_delete_user, [scope, user]),
           :ok <- Oauth.GrantLifecycle.withdraw_owner(user),
           {:ok, deleted} <- Repo.delete(user),
           :ok <- Lifecycle.run_hooks(:after_delete_user, [scope, deleted]) do
        Audit.log(scope, "user.deleted", {"user", id})
        emit(:user_deleted, %{user_id: id})
        {:ok, deleted}
      end
    end)
  end

  def delete_user(_, _), do: {:error, :unauthorized}

  defp user_delete_access(%User{id: id}, id), do: :ok

  defp user_delete_access(%User{superadmin: true, id: id}, _) do
    with {:ok, _} <- lock_superadmin_user(id), do: :ok
  end

  defp user_delete_access(_, _), do: {:error, :unauthorized}

  defp guard_owned_accounts(user_id) do
    memberships = from m in AccountUser, where: m.user_id == ^user_id, select: m.account_id

    Repo.all(
      from a in Account,
        where: a.id in subquery(memberships),
        order_by: a.id,
        lock: "FOR NO KEY UPDATE",
        select: a.id
    )

    owners =
      from m in AccountUser,
        join: ar in AccountUserRole,
        on: ar.account_user_id == m.id,
        join: role in Role,
        on: role.id == ar.role_id,
        where: role.template_key == "owner",
        select: %{account_id: m.account_id, user_id: m.user_id, locked_at: m.locked_at}

    others =
      from m in subquery(owners),
        where: m.user_id != ^user_id and is_nil(m.locked_at),
        select: m.account_id

    orphaned =
      from m in subquery(owners),
        where: m.user_id == ^user_id and m.account_id not in subquery(others)

    if Repo.exists?(orphaned), do: {:error, :last_owner}, else: :ok
  end

  defp guard_lifecycle!(:ok), do: :ok
  defp guard_lifecycle!({:error, reason}), do: Repo.rollback(reason)

  defp member_metadata(member),
    do: %{account_id: member.account_id, account_user_id: member.id, user_id: member.user_id}

  defp emit(event, metadata) do
    Repo.after_commit(fn -> :telemetry.execute([:goodbase, :accounts, event], %{}, metadata) end)
  end
end

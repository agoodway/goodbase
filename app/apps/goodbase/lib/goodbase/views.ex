defmodule GoodBase.Views do
  @moduledoc """
  Saved views of list pages (`GoodBase.Views.SavedView`): named sets of
  filters, ordered columns and an order for one page type.

  ## Page types

  A page type is a module implementing `GoodBase.Views.Page`, registered in
  `GoodBase.Views.Catalog`: the upstream `members`, then those listed under
  `config :goodbase, GoodBase.Views, pages: [...]`. It declares the
  permission that opens the page and the filters, columns and orders its
  views may hold. A view belongs to one page type and is only listed,
  opened and saved on it; saving for an unknown page type fails on `page`.

  ## Ownership and visibility

    * A **personal view** belongs to one user in one account (`user_id`)
      and only that user sees it. Any member who may open the page can
      create, rename, change, reorder and delete their own personal views.
      Nobody else, holders of `views:manage` and superadmins included, sees
      or changes it: it is `{:error, :not_found}`.
    * An **account view** (`user_id` nil) is visible to every member who
      can open the page. Creating, changing, reordering and deleting it
      needs `views:manage` as well (`{:error, :forbidden}` otherwise).

  Listing and opening views, like every write, need the page type's
  permission (`{:error, :unauthorized}` otherwise); a view in another
  account is `{:error, :not_found}`. While impersonating, views are the
  target's (`scope.user`). A user's personal views are deleted with their
  membership of the account (`delete_personal_views/2`). Account views stay
  when their creator leaves.

  ## Writes

  Writes run in `GoodBase.Authorization.permission_transaction/3` for the
  page's permission. Every group mutation (create, delete, reorder) then
  takes a transaction-scoped advisory lock of its group (the account's
  views of the page, or one user's) before reading it, so the limits (50
  personal views per user and page, 100 account views per page) hold under
  concurrent creates, and reorders can't race. A new view goes last in its
  group. Reordering takes exactly the group's current ids once each;
  anything else is `{:error, :stale}` and changes nothing.

  Saving validates strictly (`GoodBase.Views.Definition.cast/4` and the
  page's `validate_refs/2`). Loading (`resolve/2`) is tolerant: parts that
  no longer apply are left out and reported, and the stored view stays as
  it is until saved again.

  Writes to account views are recorded in the audit log (`view.created`,
  `view.updated`, `view.deleted`, `view.reordered`) with the page and view
  id only, never the name or filters. Personal views are not audited.

  After each committed change, `{:views_changed, page}` is broadcast on
  `views:<account_id>:<page>` (account views) or
  `views:<account_id>:<page>:<user_id>` (a user's personal views)
  (`subscribe/2`).
  """

  import Ecto.Query

  alias GoodBase.Accounts.Scope
  alias GoodBase.Audit
  alias GoodBase.Authorization
  alias GoodBase.Repo
  alias GoodBase.Views.{Catalog, Definition, SavedView}

  @personal_limit 50
  @account_limit 100

  @type owner :: :personal | :account
  @type error :: :unauthorized | :not_found
  @type write_error :: error() | :forbidden | :stale
  @type groups :: %{account: [SavedView.t()], personal: [SavedView.t()]}

  @doc "50: a personal view beyond this many of one user's views of a page fails on `name`."
  @spec personal_limit() :: pos_integer()
  def personal_limit, do: configured_limit(:personal_limit, @personal_limit)

  @doc "100: an account view beyond this many of a page fails on `name`."
  @spec account_limit() :: pos_integer()
  def account_limit, do: configured_limit(:account_limit, @account_limit)

  @doc "The PubSub topic of the account's views of `page`."
  @spec account_topic(Ecto.UUID.t(), String.t()) :: String.t()
  def account_topic(account_id, page), do: "views:#{account_id}:#{page}"

  @doc "The PubSub topic of a user's personal views of `page`."
  @spec personal_topic(Ecto.UUID.t(), String.t(), Ecto.UUID.t()) :: String.t()
  def personal_topic(account_id, page, user_id), do: "views:#{account_id}:#{page}:#{user_id}"

  @doc """
  Subscribes the caller to changes of the account views of `page` and the
  scope user's personal views of it: `{:views_changed, page}`.
  """
  @spec subscribe(Scope.t(), String.t()) :: :ok | {:error, term()}
  def subscribe(%Scope{account: account, user: user}, page) do
    with :ok <- Phoenix.PubSub.subscribe(GoodBase.PubSub, account_topic(account.id, page)),
         do: Phoenix.PubSub.subscribe(GoodBase.PubSub, personal_topic(account.id, page, user.id))
  end

  @doc """
  The views of `page` the scope's user sees: the account views and the
  user's personal views, each group in its order.
  """
  @spec list_views(Scope.t(), String.t()) :: {:ok, groups()} | {:error, error()}
  def list_views(scope, page_key) do
    with {:ok, page} <- fetch_page(page_key),
         {:ok, _resolved} <- authorize_page(scope, page.permission()) do
      views =
        scope
        |> visible()
        |> where([v], v.page == ^page_key)
        |> order_by([v], asc: v.position, asc: v.id)
        |> Repo.all()

      {personal, account} = Enum.split_with(views, & &1.user_id)
      {:ok, %{account: account, personal: personal}}
    end
  end

  @doc """
  Gets a view of `page` the scope's user sees (an account view or their
  own personal view). Any other view, of another page, a colleague or
  another account, is `{:error, :not_found}`.
  """
  @spec get_view(Scope.t(), String.t(), term()) :: {:ok, SavedView.t()} | {:error, error()}
  def get_view(scope, page_key, id) do
    with {:ok, page} <- fetch_page(page_key),
         {:ok, _resolved} <- authorize_page(scope, page.permission()),
         do: fetch_visible(scope, page_key, id, false)
  end

  @doc """
  Resolves a view's stored definition for loading on its page
  (`c:GoodBase.Views.Page.resolve/2`): the parts that still apply, and
  what was left out.
  """
  @spec resolve(Scope.t(), SavedView.t()) ::
          {GoodBase.Views.Page.definition(), GoodBase.Views.Page.dropped()}
  def resolve(scope, %SavedView{page: page_key} = view) do
    {:ok, page} = Catalog.fetch(page_key)
    page.resolve(scope, %{filters: view.filters, columns: view.columns, sort: view.sort})
  end

  @doc "Whether `resolve/2` left out or repaired anything a viewer should be told about."
  @spec dropped?(GoodBase.Views.Page.dropped()) :: boolean()
  def dropped?(%{filters: filters, columns: columns, repaired: repaired}),
    do: filters != [] or columns != [] or repaired != []

  @doc """
  Creates a view of `page` from `attrs`: `name`, `filters`, `columns`,
  `sort` and `owner` (`"personal"`, the default, or `"account"`, which
  needs `views:manage`). It goes last in its group. Fails on `name` when
  its group is at its limit.
  """
  @spec create_view(Scope.t(), String.t(), map()) ::
          {:ok, SavedView.t()} | {:error, Ecto.Changeset.t() | write_error()}
  def create_view(scope, page_key, attrs) do
    with {:ok, page} <- fetch_page_for_save(page_key, attrs),
         {:ok, owner} <- owner(attrs) do
      scope
      |> page_transaction(
        page.permission(),
        &insert_view(scope, page, owner, attrs, &1)
      )
      |> broadcast()
    end
  end

  defp insert_view(scope, page, owner, attrs, resolved) do
    with :ok <- may_manage(owner, resolved) do
      page_key = page.key()
      user_id = if owner == :personal, do: scope.user.id
      lock_group(scope.account.id, page_key, user_id)

      %SavedView{
        account_id: scope.account.id,
        page: page_key,
        user_id: user_id,
        created_by_id: scope.user.id,
        updated_by_id: scope.user.id
      }
      |> SavedView.changeset(attrs)
      |> Definition.cast(page, attrs, true)
      |> validate_refs(scope, page)
      |> insert_within_limit(scope, page_key, user_id)
      |> audit(scope, "view.created")
    end
  end

  defp configured_limit(key, default) do
    value = Keyword.get(Application.get_env(:goodbase, __MODULE__, []), key, default)

    if is_integer(value) and value > 0,
      do: value,
      else: raise(ArgumentError, "invalid view limit #{key}")
  end

  defp authorize_page(scope, nil), do: Authorization.authorize_member(scope)
  defp authorize_page(scope, permission), do: Authorization.authorize(scope, permission)

  defp page_transaction(scope, nil, fun), do: Authorization.member_transaction(scope, fun)

  defp page_transaction(scope, permission, fun),
    do: Authorization.permission_transaction(scope, permission, fun)

  defp fetch_page_for_save(page_key, attrs) do
    case fetch_page(page_key) do
      {:ok, page} ->
        {:ok, page}

      {:error, :not_found} ->
        {:error,
         %SavedView{}
         |> SavedView.changeset(attrs)
         |> Ecto.Changeset.add_error(:page, "is not a page with views")}
    end
  end

  defp owner(attrs) do
    case attr(attrs, :owner) do
      owner when owner in [nil, "personal", :personal] ->
        {:ok, :personal}

      owner when owner in ["account", :account] ->
        {:ok, :account}

      _other ->
        {:error,
         %SavedView{}
         |> SavedView.changeset(attrs)
         |> Ecto.Changeset.add_error(:owner, "must be personal or account")}
    end
  end

  defp attr(attrs, key) when is_map(attrs),
    do: Map.get(attrs, key, Map.get(attrs, Atom.to_string(key)))

  defp attr(_attrs, _key), do: nil

  defp has_attr?(attrs, key),
    do: Map.has_key?(attrs, key) or Map.has_key?(attrs, Atom.to_string(key))

  defp insert_within_limit(%Ecto.Changeset{valid?: false} = changeset, _scope, _page, _user),
    do: {:error, changeset}

  defp insert_within_limit(changeset, scope, page_key, user_id) do
    {count, position} =
      scope
      |> group_query(page_key, user_id)
      |> select([v], {count(v.id), max(v.position)})
      |> Repo.one()

    limit = if user_id, do: personal_limit(), else: account_limit()

    if count >= limit do
      {:error, Ecto.Changeset.add_error(changeset, :name, limit_message(user_id, limit))}
    else
      changeset
      |> Ecto.Changeset.put_change(:position, (position || -1) + 1)
      |> Repo.insert()
    end
  end

  defp limit_message(nil, limit),
    do: "can't be saved: the account already has #{limit} shared views of this page"

  defp limit_message(_user, limit),
    do: "can't be saved: you already have #{limit} personal views of this page"

  @doc """
  Updates a view the scope's user may change: their own personal view, or
  with `views:manage` an account view. `attrs` may hold `name`, `filters`,
  `columns` and `sort`; absent ones are kept. Supplied `filters` are
  validated in full, the records they name included. A supplied `page`,
  `owner` or `user_id` fails, since they never change.
  """
  @spec update_view(Scope.t(), term(), map()) ::
          {:ok, SavedView.t()} | {:error, Ecto.Changeset.t() | write_error()}
  def update_view(scope, id, attrs) do
    with_view(scope, id, false, fn view, page ->
      changeset =
        view
        |> SavedView.changeset(attrs)
        |> reject_immutable(attrs)
        |> Definition.cast(page, attrs, false)
        |> Ecto.Changeset.put_change(:updated_by_id, scope.user.id)

      changeset =
        if has_attr?(attrs, :filters), do: validate_refs(changeset, scope, page), else: changeset

      changeset |> Repo.update() |> audit(scope, "view.updated")
    end)
  end

  defp reject_immutable(changeset, attrs) do
    Enum.reduce([:page, :owner, :user_id], changeset, fn key, changeset ->
      if has_attr?(attrs, key),
        do: Ecto.Changeset.add_error(changeset, key, "can't be changed"),
        else: changeset
    end)
  end

  @doc """
  Deletes a view the scope's user may change (see `update_view/3`). The
  rest of its group keeps its order.
  """
  @spec delete_view(Scope.t(), term()) :: {:ok, SavedView.t()} | {:error, write_error()}
  def delete_view(scope, id) do
    with_view(scope, id, true, fn view, _page ->
      view |> Repo.delete() |> audit(scope, "view.deleted")
    end)
  end

  @doc """
  Reorders a group of views of `page`: the account views (`:account`,
  needs `views:manage`) or the scope user's personal views (`:personal`).
  `ids` must be exactly the group's current view ids, once each, in their
  new order; anything else is `{:error, :stale}` and changes nothing.
  Returns the group in its new order.
  """
  @spec reorder_views(Scope.t(), String.t(), owner(), [term()]) ::
          {:ok, [SavedView.t()]} | {:error, write_error()}
  def reorder_views(scope, page_key, owner, ids) when owner in [:personal, :account] do
    with {:ok, page} <- fetch_page(page_key) do
      scope
      |> page_transaction(
        page.permission(),
        &reorder_owned(scope, page_key, owner, ids, &1)
      )
      |> broadcast()
    end
  end

  defp reorder_owned(scope, page_key, owner, ids, resolved) do
    with :ok <- may_manage(owner, resolved) do
      user_id = if owner == :personal, do: scope.user.id
      lock_group(scope.account.id, page_key, user_id)
      scope |> reorder_group(page_key, user_id, ids) |> audit_reorder(scope, owner)
    end
  end

  defp reorder_group(scope, page_key, user_id, ids) do
    views =
      scope
      |> group_query(page_key, user_id)
      |> order_by([v], asc: v.position, asc: v.id)
      |> Repo.all()

    current = Enum.map(views, & &1.id)

    with {:ok, ids} <- cast_ids(ids),
         true <- length(ids) == length(current) and Enum.sort(ids) == Enum.sort(current) do
      by_id = Map.new(views, &{&1.id, &1})
      now = DateTime.utc_now()
      moved = for {id, position} <- Enum.with_index(ids), by_id[id].position != position, do: id
      put_positions(scope, page_key, user_id, ids, moved, now)

      {:ok,
       ids
       |> Enum.with_index()
       |> Enum.map(fn {id, position} ->
         view = Map.fetch!(by_id, id)
         if id in moved, do: %{view | position: position, updated_at: now}, else: view
       end)}
    else
      _stale -> {:error, :stale}
    end
  end

  defp put_positions(_scope, _page_key, _user_id, _ids, [], _now), do: :ok

  defp put_positions(scope, page_key, user_id, ids, moved, now) do
    positions = Enum.to_list(0..(length(ids) - 1))
    dumped = Enum.map(ids, &Ecto.UUID.dump!/1)

    scope
    |> group_query(page_key, user_id)
    |> join(
      :inner,
      [v],
      p in fragment(
        "SELECT * FROM unnest(?::uuid[], ?::integer[]) AS p(id, position)",
        ^dumped,
        ^positions
      ),
      on: p.id == v.id
    )
    |> where([v], v.id in ^moved)
    |> update([v, p], set: [position: p.position, updated_at: ^now])
    |> Repo.update_all([])

    :ok
  end

  defp cast_ids(ids) when is_list(ids) do
    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, acc} ->
      case Ecto.UUID.cast(id) do
        {:ok, id} -> {:cont, {:ok, [id | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, cast} -> {:ok, Enum.reverse(cast)}
      :error -> :error
    end
  end

  defp cast_ids(_ids), do: :error

  @doc """
  Deletes `user_id`'s personal views in `account_id`, every page type. For
  use inside the transaction that removes the user's membership of the
  account (`GoodBase.Accounts.delete_account_member/2`). Returns the page
  types whose views it deleted, for `broadcast_personal/3` once committed.
  """
  @spec delete_personal_views(Ecto.UUID.t(), Ecto.UUID.t()) :: {:ok, [String.t()]}
  def delete_personal_views(account_id, user_id) do
    {_count, pages} =
      from(v in SavedView,
        where: v.account_id == ^account_id and v.user_id == ^user_id,
        select: v.page
      )
      |> Repo.delete_all()

    {:ok, Enum.uniq(pages)}
  end

  @doc """
  Broadcasts that `user_id`'s personal views of each of `pages` changed,
  after the change committed.
  """
  @spec broadcast_personal(Ecto.UUID.t(), Ecto.UUID.t(), [String.t()]) :: :ok
  def broadcast_personal(account_id, user_id, pages) do
    Enum.each(pages, fn page ->
      Phoenix.PubSub.broadcast(
        GoodBase.PubSub,
        personal_topic(account_id, page, user_id),
        {:views_changed, page}
      )
    end)
  end

  defp fetch_page(page_key) do
    case Catalog.fetch(page_key) do
      {:ok, page} -> {:ok, page}
      :error -> {:error, :not_found}
    end
  end

  # Lock the group before the view, as reorder does, so delete and reorder can't deadlock.
  defp with_view(scope, id, group?, fun) do
    with {:ok, view} <- fetch_visible(scope, nil, id, false),
         {:ok, page} <- fetch_page(view.page) do
      scope
      |> page_transaction(
        page.permission(),
        &write_visible(scope, view, page, group?, fun, &1)
      )
      |> broadcast()
    end
  end

  defp write_visible(scope, view, page, group?, fun, resolved) do
    if group?, do: lock_group(view.account_id, view.page, view.user_id)

    with {:ok, view} <- fetch_visible(scope, view.page, view.id, true),
         :ok <- may_manage(if(view.user_id, do: :personal, else: :account), resolved),
         do: fun.(view, page)
  end

  defp fetch_visible(%Scope{account: %{id: _}} = scope, page_key, id, lock?) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         query = scope |> visible() |> where([v], v.id == ^id),
         query = if(page_key, do: where(query, [v], v.page == ^page_key), else: query),
         query = if(lock?, do: lock(query, "FOR UPDATE"), else: query),
         %SavedView{} = view <- Repo.one(query) do
      {:ok, view}
    else
      _missing -> {:error, :not_found}
    end
  end

  defp fetch_visible(_scope, _page_key, _id, _lock?), do: {:error, :not_found}

  defp visible(scope) do
    from(v in SavedView,
      where: v.account_id == ^scope.account.id,
      where: is_nil(v.user_id) or v.user_id == ^scope.user.id
    )
  end

  defp may_manage(:personal, _resolved), do: :ok

  defp may_manage(:account, resolved) do
    if MapSet.member?(resolved.permissions, "views:manage"),
      do: :ok,
      else: {:error, :forbidden}
  end

  defp validate_refs(%Ecto.Changeset{} = changeset, scope, page) do
    filters = Ecto.Changeset.get_field(changeset, :filters)

    if is_nil(filters) or Keyword.has_key?(changeset.errors, :filters) do
      changeset
    else
      case page.validate_refs(scope, filters) do
        :ok ->
          changeset

        {:error, errors} ->
          errors |> Map.keys() |> Enum.sort() |> Enum.reduce(changeset, &ref_error/2)
      end
    end
  end

  defp ref_error(param, changeset) do
    Ecto.Changeset.add_error(
      changeset,
      :filters,
      "names a #{Definition.filter_name(param)} this account doesn't have",
      filter: param
    )
  end

  defp group_query(scope, page_key, nil) do
    from(v in SavedView,
      where: v.account_id == ^scope.account.id and v.page == ^page_key and is_nil(v.user_id)
    )
  end

  defp group_query(scope, page_key, user_id) do
    from(v in SavedView,
      where: v.account_id == ^scope.account.id and v.page == ^page_key and v.user_id == ^user_id
    )
  end

  defp lock_group(account_id, page_key, user_id) do
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
      "saved_views:#{account_id}:#{page_key}:#{user_id || "account"}"
    ])

    :ok
  end

  defp audit({:ok, %SavedView{user_id: nil} = view} = result, scope, action) do
    :ok = Audit.log(scope, action, {"saved_view", view.id}, metadata: %{"page" => view.page})
    result
  end

  defp audit(result, _scope, _action), do: result

  defp audit_reorder({:ok, [%SavedView{} = view | _rest]} = result, scope, :account) do
    :ok =
      Audit.log(scope, "view.reordered", {"saved_view", view.id},
        metadata: %{"page" => view.page}
      )

    result
  end

  defp audit_reorder(result, _scope, _owner), do: result

  defp broadcast({:ok, %SavedView{} = view} = result) do
    notify(view.account_id, view.page, view.user_id)
    result
  end

  defp broadcast({:ok, [%SavedView{} = view | _rest]} = result) do
    notify(view.account_id, view.page, view.user_id)
    result
  end

  defp broadcast(result), do: result

  defp notify(account_id, page, nil),
    do:
      Phoenix.PubSub.broadcast(
        GoodBase.PubSub,
        account_topic(account_id, page),
        {:views_changed, page}
      )

  defp notify(account_id, page, user_id), do: broadcast_personal(account_id, user_id, [page])
end

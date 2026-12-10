defmodule GoodBaseWeb.AccountUsersLive do
  @moduledoc """
  The members of the current account.

  Needs `members:view`. Add User needs `members:invite`, Remove needs
  `members:remove` and Edit roles needs `members:assign_roles`. Impersonate
  shows on each member the viewer may impersonate
  (`GoodBase.Authorization.impersonatable_user_ids/2`) and, once confirmed,
  posts to `GoodBaseWeb.ImpersonationController`, which writes the session.
  Controls follow `current_scope`; the context functions check again on
  every action.

  The list has saved views (`GoodBase.Views`, page type
  `GoodBase.Views.Pages.Members`): its filters (a LiveFilter bar), columns
  and order live in the URL (`GoodBaseWeb.ViewState`) and can be saved as
  a personal view, or with `views:manage` as one for everyone in the
  account. It is the reference for adopting views on a list.
  """
  use GoodBaseWeb, :live_view

  import GoodBaseWeb.AccountUserRolesComponent, only: [edit_roles_form: 1]

  alias GoodBase.Accounts
  alias GoodBase.Authorization
  alias GoodBase.Views
  alias GoodBase.Views.Pages.Members
  alias GoodBaseWeb.AccountUserFormComponent
  alias GoodBaseWeb.Shared.MemberDisplayHelpers
  alias GoodBaseWeb.ViewState
  alias Plug.Conn.Query

  @column_labels %{
    "email" => "Email",
    "roles" => "Roles",
    "joined" => "Joined",
    "confirmed" => "Confirmed"
  }
  @filter_labels %{"email" => "Email", "role" => "Role"}

  on_mount {GoodBaseWeb.UserAuth, {:require_permission, "members:view"}}

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Views.subscribe(socket.assigns.current_scope, Members.key())

    {:ok,
     assign(socket,
       active_nav: :account_users,
       removing: nil,
       impersonating: nil,
       trigger_impersonate: false,
       view_dialog: nil,
       view_announcement: nil,
       column_announcement: nil
     )}
  end

  @impl true
  def handle_params(params, url, socket) do
    uri = URI.parse(url)

    # Only the query string is the list's state; path parameters are not.
    socket =
      socket
      |> assign(:path, uri.path)
      |> load_page(Query.decode(uri.query || ""))

    {:noreply, apply_action(socket, socket.assigns.live_action, params)}
  end

  @doc false
  # Called by `GoodBaseWeb.UserAuth` once `current_scope` was reloaded.
  def permissions_changed(socket) do
    socket |> load_page(socket.assigns.url_params) |> revalidate_action()
  end

  # The views, the URL's view state, the filter bar and the members, in that
  # order: the state decides the filters, and the filters the members.
  defp load_page(socket, params) do
    scope = socket.assigns.current_scope
    roles = Authorization.list_roles(scope)
    views = list_views(scope)
    state = ViewState.load(Members, params, &fetch_view(scope, views, &1))
    config = filter_config(roles)
    {parsed, _other} = LiveFilter.from_params(state.filters, config)
    filters = offered_filters(parsed)

    socket
    |> assign(
      url_params: params,
      view_state: state,
      views: views,
      roles: roles,
      roles_by_id: Map.new(roles, &{&1.id, &1}),
      list_options: [{:sort, sort_option(state.sort)} | list_options(filters)]
    )
    |> LiveFilter.init(config, filters)
    |> load_members()
    |> replace_url(state)
  end

  defp load_members(socket) do
    scope = socket.assigns.current_scope
    members = Accounts.list_account_members(scope.account.id, socket.assigns.list_options)
    impersonatable = Authorization.impersonatable_user_ids(scope, Enum.map(members, & &1.user_id))

    socket
    |> assign(:impersonatable_user_ids, impersonatable)
    |> assign(:user_count, length(members))
    |> assign(:filtered?, Enum.any?(socket.assigns.list_options, &(elem(&1, 0) != :sort)))
    |> stream(:account_users, members, reset: true)
  end

  defp list_views(scope) do
    case Views.list_views(scope, Members.key()) do
      {:ok, views} -> views
      {:error, _reason} -> %{account: [], personal: []}
    end
  end

  # Views come from the list just loaded, so the bar and the list agree.
  defp fetch_view(scope, views, id) do
    case find_view(views, id) do
      nil ->
        :error

      view ->
        {definition, dropped} = Views.resolve(scope, view)
        {:ok, definition, dropped}
    end
  end

  defp find_view(views, id), do: Enum.find(views.account ++ views.personal, &(&1.id == id))

  # A URL naming a view the member doesn't see says so once; the flash
  # outlives the patch that drops the view from the URL.
  defp replace_url(socket, %{replace: nil}), do: socket

  defp replace_url(socket, state) do
    socket =
      if :view_missing in state.notices,
        do:
          put_flash(socket, :error, "That view no longer exists, so the default view is shown."),
        else: socket

    push_patch(socket, to: with_query(socket.assigns.path, state.replace), replace: true)
  end

  ## Filters

  defp filter_config(roles) do
    [
      LiveFilter.text(:email,
        label: "Email",
        operators: [:ilike, :eq],
        default_operator: :ilike,
        mode: :command
      ),
      LiveFilter.select(:role,
        label: "Role",
        operators: [:eq],
        options: Enum.map(roles, &{&1.name, &1.id}),
        always_on: true
      )
    ]
  end

  # Keeps the filters whose operator the bar offers (see app/AGENTS.md).
  defp offered_filters(filters) do
    Enum.flat_map(filters, fn filter ->
      cond do
        filter.operator in filter.config.operators -> [filter]
        filter.config.always_on -> [LiveFilter.Filter.new(filter.config)]
        true -> []
      end
    end)
  end

  defp list_options(filters) do
    for filter <- filters, {:ok, option} <- [list_option(filter)], do: option
  end

  # LiveFilter has already taken the `*` wildcards off an ilike value.
  defp list_option(%{field: :email, operator: :ilike, value: value}),
    do: text_option(:contains, value)

  defp list_option(%{field: :email, operator: :eq, value: value}), do: text_option(:eq, value)

  defp list_option(%{field: :role, operator: :eq, value: <<_::binary-size(36)>> = id}) do
    with {:ok, role_id} <- Ecto.UUID.cast(id), do: {:ok, {:role_id, role_id}}
  end

  defp list_option(_filter), do: :error

  # PostgreSQL text cannot hold U+0000, so no email can match such a value.
  defp text_option(match, value) when is_binary(value) and value != "" do
    if String.contains?(value, <<0>>), do: :error, else: {:ok, {:email, {match, value}}}
  end

  defp text_option(_match, _value), do: :error

  defp sort_option(sort) do
    [field, direction] = String.split(sort, ".")
    {String.to_existing_atom(field), String.to_existing_atom(direction)}
  end

  defp apply_action(socket, :index, _params) do
    assign(socket, page_title: "Users", breadcrumbs: [%{label: "Users"}], editing: nil)
  end

  defp apply_action(socket, :new, _params) do
    path = list_path(socket.assigns)

    if Authorization.can?(socket.assigns.current_scope, "members:invite") do
      assign(socket,
        page_title: "Add User",
        editing: nil,
        breadcrumbs: [%{label: "Users", to: path}, %{label: "Add User"}]
      )
    else
      deny(socket)
    end
  end

  defp apply_action(socket, :edit_roles, %{"id" => id}) do
    path = list_path(socket.assigns)

    with {:ok, member} <- Accounts.get_account_member(socket.assigns.current_account.id, id),
         true <- can_edit_roles?(socket.assigns.current_scope, member, socket.assigns.roles_by_id) do
      assign(socket,
        page_title: "Edit roles",
        editing: member,
        breadcrumbs: [%{label: "Users", to: path}, %{label: "Edit roles"}]
      )
    else
      _ -> deny(socket)
    end
  end

  # A permission change may have taken away the form that is open.
  defp revalidate_action(%{assigns: %{live_action: :index}} = socket), do: socket

  defp revalidate_action(%{assigns: %{live_action: :new}} = socket),
    do: apply_action(socket, :new, %{})

  defp revalidate_action(%{assigns: %{live_action: :edit_roles, editing: %{id: id}}} = socket),
    do: apply_action(socket, :edit_roles, %{"id" => id})

  defp revalidate_action(socket), do: socket

  defp deny(socket) do
    socket
    |> put_flash(:error, MemberDisplayHelpers.error_message(:unauthorized))
    |> push_patch(to: list_path(socket.assigns))
  end

  @impl true
  def handle_event("ask_remove", %{"id" => id, "email" => email}, socket)
      when is_binary(id) and is_binary(email) do
    {:noreply, assign(socket, :removing, %{id: id, email: email})}
  end

  def handle_event("cancel_remove", _params, socket) do
    {:noreply, assign(socket, :removing, nil)}
  end

  def handle_event("ask_impersonate", %{"user_id" => id, "email" => email}, socket)
      when is_binary(id) and is_binary(email) do
    {:noreply, assign(socket, :impersonating, %{user_id: id, email: email})}
  end

  def handle_event("cancel_impersonate", _params, socket) do
    {:noreply, assign(socket, :impersonating, nil)}
  end

  # The controller checks the start again: this only submits the form to it.
  def handle_event("impersonate", _params, %{assigns: %{impersonating: %{}}} = socket) do
    {:noreply, assign(socket, :trigger_impersonate, true)}
  end

  def handle_event("delete", %{"id" => id}, socket) when is_binary(id) do
    scope = socket.assigns.current_scope
    socket = assign(socket, :removing, nil)

    case Accounts.delete_account_member(scope, id) do
      :ok ->
        {:noreply, socket |> load_members() |> put_flash(:info, "User removed from account.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, MemberDisplayHelpers.error_message(reason))}
    end
  end

  def handle_event("save_roles", %{"member_id" => id} = params, socket) when is_binary(id) do
    role_ids = role_ids(params)

    case Authorization.set_member_roles(socket.assigns.current_scope, id, role_ids) do
      {:ok, _member} ->
        {:noreply,
         socket
         |> put_flash(:info, "Roles updated.")
         |> push_patch(to: list_path(socket.assigns))}

      {:error, reason} ->
        {:noreply,
         socket
         |> put_flash(:error, MemberDisplayHelpers.error_message(reason))
         |> push_patch(to: list_path(socket.assigns))}
    end
  end

  ## Views

  def handle_event("toggle_column", %{"column" => column}, socket) when is_binary(column) do
    columns = socket.assigns.view_state.columns

    columns =
      if column in columns, do: List.delete(columns, column), else: columns ++ [column]

    {:noreply, patch_state(socket, columns: columns)}
  end

  def handle_event("move_column", %{"column" => column, "direction" => direction}, socket)
      when direction in ["up", "down"] do
    case move(socket.assigns.view_state.columns, column, direction) do
      {:ok, columns, index} ->
        note = "#{column_label(column)} moved to position #{index + 1} of #{length(columns)}."
        {:noreply, socket |> assign(:column_announcement, note) |> patch_state(columns: columns)}

      :error ->
        {:noreply, socket}
    end
  end

  def handle_event("reset_view", _params, socket),
    do: {:noreply, patch_state(socket, reset: true)}

  def handle_event("save_view", _params, socket) do
    state = socket.assigns.view_state

    with {:saved, id} <- state.view,
         {:ok, _view} <-
           Views.update_view(socket.assigns.current_scope, id, definition_attrs(state)) do
      {:noreply, socket |> put_flash(:info, "View saved.") |> patch_state(reset: true)}
    else
      {:built_in, _key} -> {:noreply, socket}
      {:error, reason} -> {:noreply, put_flash(socket, :error, view_error(reason))}
    end
  end

  def handle_event("open_save_as", _params, socket) do
    form = view_form(%{"name" => "", "owner" => "personal"})
    {:noreply, assign(socket, :view_dialog, %{kind: :save_as, form: form})}
  end

  # The context refuses an account view without `views:manage`, so a forged
  # owner changes nothing.
  def handle_event("save_view_as", %{"view" => %{"name" => name} = form}, socket)
      when is_binary(name) do
    attrs =
      socket.assigns.view_state
      |> definition_attrs()
      |> Map.merge(%{"name" => name, "owner" => Map.get(form, "owner", "personal")})

    case Views.create_view(socket.assigns.current_scope, Members.key(), attrs) do
      {:ok, view} ->
        {:noreply,
         socket
         |> assign(:view_dialog, nil)
         |> put_flash(:info, "View saved.")
         |> patch_state(view: {:saved, view.id})}

      {:error, reason} ->
        {:noreply, dialog_error(socket, reason)}
    end
  end

  def handle_event("move_view", %{"id" => id, "direction" => direction}, socket)
      when direction in ["up", "down"] do
    views = socket.assigns.views

    with %{} = view <- find_view(views, id),
         owner = if(view.user_id, do: :personal, else: :account),
         {:ok, ids, index} <- move(Enum.map(views[owner], & &1.id), view.id, direction),
         {:ok, group} <-
           Views.reorder_views(socket.assigns.current_scope, Members.key(), owner, ids) do
      note = "#{view.name} moved to position #{index + 1} of #{length(group)}."
      {:noreply, assign(socket, views: Map.put(views, owner, group), view_announcement: note)}
    else
      {:error, reason} -> {:noreply, put_flash(socket, :error, view_error(reason))}
      _missing -> {:noreply, socket}
    end
  end

  def handle_event("rename_view", %{"id" => id}, socket) do
    case find_view(socket.assigns.views, id) do
      nil ->
        {:noreply, socket}

      view ->
        form = view_form(%{"name" => view.name})
        {:noreply, assign(socket, :view_dialog, %{kind: :rename, id: view.id, form: form})}
    end
  end

  def handle_event(
        "save_rename",
        %{"view" => %{"name" => name}},
        %{assigns: %{view_dialog: %{kind: :rename, id: id}}} = socket
      )
      when is_binary(name) do
    scope = socket.assigns.current_scope

    case Views.update_view(scope, id, %{"name" => name}) do
      {:ok, _view} ->
        {:noreply,
         socket
         |> assign(view_dialog: nil, views: list_views(scope))
         |> put_flash(:info, "View renamed.")}

      {:error, reason} ->
        {:noreply, dialog_error(socket, reason)}
    end
  end

  # A view shared with the account asks first; a personal one goes at once.
  def handle_event("delete_view", %{"id" => id}, socket) do
    case find_view(socket.assigns.views, id) do
      nil ->
        {:noreply, socket}

      %{user_id: nil} = view ->
        {:noreply, assign(socket, :view_dialog, %{kind: :delete, view: view})}

      view ->
        {:noreply, delete_view(socket, view)}
    end
  end

  def handle_event(
        "confirm_delete_view",
        _params,
        %{assigns: %{view_dialog: %{kind: :delete, view: view}}} = socket
      ) do
    {:noreply, socket |> assign(:view_dialog, nil) |> delete_view(view)}
  end

  def handle_event("close_view_dialog", _params, socket),
    do: {:noreply, assign(socket, :view_dialog, nil)}

  # Forged or malformed events end here.
  def handle_event(event, _params, socket) when event in ["delete", "save_roles"],
    do: {:noreply, put_flash(socket, :error, MemberDisplayHelpers.error_message(:not_found))}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # Only strings: a forged event can send anything.
  defp role_ids(%{"role_ids" => ids}) when is_list(ids),
    do: ids |> Enum.filter(&is_binary/1) |> Enum.reject(&(&1 == ""))

  defp role_ids(_params), do: []

  # The row controls only mirror what the context functions enforce.
  defp can_remove?(scope, member, roles_by_id) do
    Authorization.can?(scope, "members:remove") and member.user_id != scope.user.id and
      covers_all?(scope, member, roles_by_id)
  end

  defp can_edit_roles?(scope, member, roles_by_id) do
    Authorization.can?(scope, "members:assign_roles") and
      (scope.owner? or not Enum.any?(member.roles, &(&1.template_key == "owner"))) and
      Enum.all?(member.roles, &Map.has_key?(roles_by_id, &1.id))
  end

  defp covers_all?(scope, member, roles_by_id) do
    Enum.all?(member.roles, fn role ->
      case Map.fetch(roles_by_id, role.id) do
        {:ok, full} -> Authorization.covers_role?(scope, full)
        :error -> false
      end
    end)
  end

  @impl true
  def handle_info({:livefilter, :updated, params}, socket),
    do: {:noreply, patch_state(socket, filters: params)}

  def handle_info({:views_changed, _page}, socket),
    do: {:noreply, load_page(socket, socket.assigns.url_params)}

  def handle_info(_message, socket), do: {:noreply, socket}

  defp patch_state(socket, changes) do
    params = ViewState.params(Members, socket.assigns.view_state, changes)
    push_patch(socket, to: with_query(users_path(socket.assigns.current_account), params))
  end

  # Deleting the open view shows the default one. The list it was opened
  # from forgets it too, so the change broadcast doesn't report it missing.
  defp delete_view(socket, view) do
    scope = socket.assigns.current_scope

    case Views.delete_view(scope, view.id) do
      {:ok, _view} when socket.assigns.view_state.view == {:saved, view.id} ->
        socket
        |> assign(:url_params, %{})
        |> put_flash(:info, "View deleted.")
        |> push_patch(to: users_path(socket.assigns.current_account))

      {:ok, _view} ->
        socket |> assign(:views, list_views(scope)) |> put_flash(:info, "View deleted.")

      {:error, reason} ->
        put_flash(socket, :error, view_error(reason))
    end
  end

  # A bad name stays in the dialog; any other failure closes it and says why.
  defp dialog_error(socket, %Ecto.Changeset{} = changeset) do
    if Keyword.has_key?(changeset.errors, :name) do
      form = to_form(%{changeset | action: :insert}, as: :view)
      assign(socket, :view_dialog, %{socket.assigns.view_dialog | form: form})
    else
      socket |> assign(:view_dialog, nil) |> put_flash(:error, view_error(changeset))
    end
  end

  defp dialog_error(socket, reason),
    do: socket |> assign(:view_dialog, nil) |> put_flash(:error, view_error(reason))

  defp view_form(params), do: to_form(params, as: :view)

  defp definition_attrs(state),
    do: state |> ViewState.definition() |> Map.new(fn {key, value} -> {to_string(key), value} end)

  defp view_error(%Ecto.Changeset{errors: [{field, error} | _rest]}),
    do: "The view could not be saved: #{field} #{translate_error(error)}."

  defp view_error(:forbidden), do: "Only admins can change views shared with everyone."
  defp view_error(:stale), do: "The views changed meanwhile. Try again."
  defp view_error(:not_found), do: "That view no longer exists."
  defp view_error(_reason), do: MemberDisplayHelpers.error_message(:unauthorized)

  # `item` moved one place up or down `list`, with its new index.
  defp move(list, item, direction) do
    with index when is_integer(index) <- Enum.find_index(list, &(&1 == item)),
         target = if(direction == "up", do: index - 1, else: index + 1),
         true <- target >= 0 and target < length(list) do
      {:ok, list |> List.delete_at(index) |> List.insert_at(target, item), target}
    else
      _cannot -> :error
    end
  end

  # A column's name, as the picker and the table show it.
  defp column_label(column), do: Map.get(@column_labels, column, column)

  ## Paths

  defp users_path(account), do: ~p"/dashboard/accounts/#{account.slug}/users"

  # The list as it is shown, to come back to from a dialog.
  defp list_path(assigns),
    do: with_query(users_path(assigns.current_account), assigns.view_state.params)

  defp with_query(path, params) when params == %{}, do: path
  defp with_query(path, params), do: path <> "?" <> URI.encode_query(params)

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign(
        users_path: users_path(assigns.current_account),
        list_path: list_path(assigns),
        query: query(assigns.view_state.params),
        can_invite?: Authorization.can?(assigns.current_scope, "members:invite"),
        can_remove_others?: Authorization.can?(assigns.current_scope, "members:remove")
      )
      |> assign(view_assigns(assigns))

    ~H"""
    <div id="account-users-page" class="space-y-6">
      <.header icon="hero-users">
        Users
        <:subtitle>
          <span id="account-users-count">
            <%= if @filtered? do %>
              {@user_count} matching {if @user_count == 1, do: "user", else: "users"}.
            <% else %>
              {@user_count} {if @user_count == 1, do: "user", else: "users"} in this account.
            <% end %>
          </span>
        </:subtitle>
        <:actions>
          <.button
            :if={@can_invite?}
            id="add-account-user"
            patch={"#{@users_path}/new#{@query}"}
            variant="primary"
            size="sm"
            icon="hero-plus-mini"
          >
            Add user
          </.button>
        </:actions>
      </.header>

      <.view_bar
        id="members-view-bar"
        name={@view_name}
        modified={@view_state.modified?}
        savable={@savable?}
      >
        <:views>
          <.view_nav
            id="members-views"
            built_in={@nav.built_in}
            account={@nav.account}
            personal={@nav.personal}
          />
        </:views>
        <:actions>
          <.manage_views
            id="members-manage-views"
            views={@manageable}
            announcement={@view_announcement}
          />
          <.column_picker
            id="members-columns"
            options={@column_options}
            columns={@view_state.columns}
            required={Members.required_columns()}
            announcement={@column_announcement}
          />
        </:actions>
      </.view_bar>

      <.notice :if={@dropped != []} id="members-view-dropped" kind="warning">
        Parts of this view no longer apply, so the list leaves them out: {Enum.join(@dropped, ", ")}.
      </.notice>

      <div id="account-users-filters" class="flex flex-wrap items-center gap-2">
        <LiveFilter.bar filter={@livefilter} theme={:neutral} variant={:neutral} />
      </div>

      <.table id="account-users" rows={@streams.account_users}>
        <:col
          :let={{_id, member}}
          :for={column <- @view_state.columns}
          label={column_label(column)}
          sort={column_sort(@view_state, @users_path, column)}
        >
          <.member_cell column={column} member={member} />
        </:col>
        <:action :let={{_id, member}}>
          <.button
            :if={can_edit_roles?(@current_scope, member, @roles_by_id)}
            id={"edit-roles-#{member.id}"}
            patch={"#{@users_path}/#{member.id}/roles#{@query}"}
            variant="ghost"
            size="sm"
            icon="hero-pencil-square-mini"
            aria-label={"Edit roles of #{member.user.email}"}
          >
            Edit roles
          </.button>
        </:action>
        <:action :let={{_id, member}}>
          <.button
            :if={MapSet.member?(@impersonatable_user_ids, member.user_id)}
            id={"impersonate-#{member.id}"}
            type="button"
            variant="ghost"
            size="sm"
            icon="hero-eye-mini"
            phx-click={
              JS.push("ask_impersonate", value: %{user_id: member.user_id, email: member.user.email})
            }
            aria-label={"Impersonate #{member.user.email}"}
          >
            Impersonate
          </.button>
        </:action>
        <:action :let={{_id, member}}>
          <.button
            :if={can_remove?(@current_scope, member, @roles_by_id)}
            id={"remove-#{member.id}"}
            type="button"
            variant="ghost"
            size="sm"
            icon="hero-trash-mini"
            phx-click={JS.push("ask_remove", value: %{id: member.id, email: member.user.email})}
            aria-label={"Remove #{member.user.email}"}
          >
            Remove
          </.button>
          <%!-- Focusable so the reason is reachable; it sends no event. --%>
          <.button
            :if={@can_remove_others? and member.user_id == @current_scope.user.id}
            id={"remove-self-#{member.id}"}
            type="button"
            variant="ghost"
            size="sm"
            icon="hero-trash-mini"
            aria-disabled="true"
            aria-describedby="remove-self-reason"
            title="You can't remove yourself from this account."
          >
            Remove
          </.button>
          <span
            :if={@can_remove_others? and member.user_id == @current_scope.user.id}
            id="remove-self-reason"
            class="sr-only"
          >
            You can't remove yourself from this account.
          </span>
        </:action>
      </.table>
    </div>

    <.confirm_dialog
      :if={@removing}
      id="confirm-remove-user"
      title="Remove user"
      confirm_label="Remove user"
      on_confirm={JS.push("delete", value: %{id: @removing.id})}
      on_cancel="cancel_remove"
    >
      <strong>{@removing.email}</strong> loses access to this account at once.
    </.confirm_dialog>

    <.confirm_dialog
      :if={@impersonating}
      id="confirm-impersonate-user"
      title="Impersonate user"
      confirm_label="Impersonate"
      destructive={false}
      on_confirm={JS.push("impersonate")}
      on_cancel="cancel_impersonate"
    >
      Act as <strong>{@impersonating.email}</strong>
      for up to {GoodBase.Accounts.Impersonation.duration_minutes()} minutes. You see and do what
      they can in this account until you stop.
    </.confirm_dialog>

    <.form
      :if={@impersonating}
      for={%{}}
      id="impersonate-form"
      action={~p"/dashboard/accounts/#{@current_account.slug}/impersonation"}
      phx-trigger-action={@trigger_impersonate}
      class="hidden"
    >
      <input type="hidden" name="user_id" value={@impersonating.user_id} />
    </.form>

    <.save_view_dialog
      :if={match?(%{kind: :save_as}, @view_dialog)}
      id="save-view"
      form={@view_dialog.form}
      show_owner={@can_manage_views?}
    />

    <.save_view_dialog
      :if={match?(%{kind: :rename}, @view_dialog)}
      id="rename-view"
      form={@view_dialog.form}
      title="Rename view"
      submit_label="Rename"
      on_submit="save_rename"
    />

    <.delete_view_dialog
      :if={match?(%{kind: :delete}, @view_dialog)}
      id="delete-view"
      name={@view_dialog.view.name}
    />

    <.editor_dialog
      :if={@live_action == :new and @can_invite?}
      id="account-user-modal"
      title={@page_title}
      on_cancel={JS.patch(@list_path)}
    >
      <.live_component
        module={AccountUserFormComponent}
        id="account-user-form-component"
        account={@current_account}
        scope={@current_scope}
        roles={@roles}
        patch={@list_path}
      />
    </.editor_dialog>

    <.editor_dialog
      :if={@live_action == :edit_roles and @editing}
      id="account-user-roles-modal"
      title="Edit roles"
      on_cancel={JS.patch(@list_path)}
    >
      <.edit_roles_form member={@editing} roles={@roles} scope={@current_scope} patch={@list_path} />
    </.editor_dialog>
    """
  end

  attr :column, :string, required: true
  attr :member, :map, required: true

  defp member_cell(%{column: "email"} = assigns) do
    ~H"""
    <span class="font-medium">{@member.user.email}</span>
    """
  end

  defp member_cell(%{column: "roles"} = assigns) do
    ~H"""
    <div class="flex flex-wrap gap-1">
      <.status_badge :for={role <- @member.roles} id={"member-role-#{@member.id}-#{role.id}"}>
        {role.name}
      </.status_badge>
    </div>
    """
  end

  defp member_cell(%{column: "joined"} = assigns) do
    ~H"""
    <span class="font-mono text-xs">{MemberDisplayHelpers.format_date(@member.inserted_at)}</span>
    """
  end

  defp member_cell(%{column: "confirmed"} = assigns) do
    ~H"""
    <span :if={@member.user.confirmed_at} class="font-mono text-xs">
      {MemberDisplayHelpers.format_date(@member.user.confirmed_at)}
    </span>
    <.status_badge :if={is_nil(@member.user.confirmed_at)}>Unconfirmed</.status_badge>
    """
  end

  defp column_sort(state, path, column) do
    case ViewState.sort_link(Members, state, column) do
      {direction, params} -> %{direction: direction, patch: with_query(path, params)}
      nil -> nil
    end
  end

  defp query(params) when params == %{}, do: ""
  defp query(params), do: "?" <> URI.encode_query(params)

  # What the view bar, the views menu and the notice show.
  defp view_assigns(assigns) do
    state = assigns.view_state
    views = assigns.views
    can_manage? = Authorization.can?(assigns.current_scope, "views:manage")

    current =
      case state.view do
        {:saved, id} -> find_view(views, id)
        {:built_in, _key} -> nil
      end

    [
      can_manage_views?: can_manage?,
      nav: nav(state, views, users_path(assigns.current_account)),
      view_name: view_name(state.view, current),
      savable?: current != nil and (current.user_id != nil or can_manage?),
      manageable: if(can_manage?, do: views.account, else: []) ++ views.personal,
      dropped: dropped_parts(state.dropped),
      column_options: Enum.map(Members.columns(), &{&1, column_label(&1)})
    ]
  end

  defp nav(state, views, path) do
    item = fn view, key, label ->
      %{
        id: "members-view-#{key}",
        label: label,
        patch: with_query(path, ViewState.params(Members, state, view: view)),
        current: state.view == view
      }
    end

    %{
      built_in: for(v <- Members.built_in_views(), do: item.({:built_in, v.key}, v.key, v.label)),
      account: for(v <- views.account, do: item.({:saved, v.id}, v.id, v.name)),
      personal: for(v <- views.personal, do: item.({:saved, v.id}, v.id, v.name))
    }
  end

  defp view_name({:saved, _id}, %{name: name}), do: name

  defp view_name(view, _current) do
    key = with {:built_in, key} <- view, do: key
    Enum.find_value(Members.built_in_views(), "All", &(&1.key == key && &1.label))
  end

  defp dropped_parts(nil), do: []

  defp dropped_parts(dropped) do
    Enum.map(dropped.filters, &"the #{Map.get(@filter_labels, &1, &1)} filter") ++
      Enum.map(dropped.columns, &"the “#{&1}” column") ++
      Enum.map(dropped.repaired, fn
        :columns -> "the column order"
        :sort -> "the sort order"
      end)
  end
end

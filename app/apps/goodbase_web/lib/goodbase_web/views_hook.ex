defmodule GoodBaseWeb.ViewsHook do
  @moduledoc """
  Saved views (`GoodBase.Views`) on a list LiveView: everything but the
  page's own filters, query and cells. `GoodBaseWeb.AccountUsersLive` is the
  reference.

  In `mount/3`, attach it with the page type and the labels:

      socket
      |> ViewsHook.attach(MyApp.Views.Pages.Orders,
        path: &~p"/dashboard/accounts/\#{&1.assigns.current_account.slug}/orders",
        columns: %{"number" => "Number", "total" => "Total"},
        filters: %{"status" => "Status"}
      )

  In `handle_params/3`, call `load/1` first. It reads the URL's query
  string (never path parameters), loads the views and the state
  (`GoodBaseWeb.ViewState`), and assigns `@saved_views`. Then build the
  list from `@saved_views.state`: its `filters` go to
  `LiveFilter.from_params/2`, and its `sort` and `columns` to the query and
  the table.

  Render `bar/1` above the filter bar, `dialogs/1` once, and give each
  column header `sort/2`.

  The hook handles, and halts:

    * the events of `GoodBaseWeb.Components.Views` with their default
      names (`save_view`, `toggle_column`, `move_view`, ...) and
      `save_rename`, so a page must not use these names for its own events
    * `{:livefilter, :updated, params}`, so a page has one filter bar. It
      replaces the filters and keeps the text.
    * `view_text` with the page's text parameters (`%{"q" => "billing"}`),
      from the page's search input. It replaces only those, dropping blank
      ones, and replaces the browser history entry instead of adding one.
    * `{:views_changed, page}` for its page type, which reloads the page
      through `handle_params/3`

  Every change patches the URL: the URL is the state. Options:

    * `:path` - the list's path, from the socket; patches and `url/1` use
      it. Defaults to the current path, which is wrong for a page whose
      dialogs have their own paths (`/users/new`).
    * `:columns` and `:filters` - labels by key, for the column picker,
      the headers and the notice that names what a view left out
  """
  use Phoenix.Component

  import GoodBaseWeb.CoreComponents, only: [translate_error: 1]
  import GoodBaseWeb.Components.Status, only: [notice: 1]
  import GoodBaseWeb.Components.Views

  alias GoodBase.Authorization
  alias GoodBase.Views
  alias GoodBaseWeb.ViewState
  alias Phoenix.LiveView
  alias Plug.Conn.Query

  @events ~w(toggle_column move_column reset_view save_view open_save_as save_view_as
             move_view rename_view save_rename delete_view confirm_delete_view close_view_dialog
             view_text)

  @typedoc """
  `@saved_views`: the page type, the labels, the `state`
  (`t:GoodBaseWeb.ViewState.t/0`), the `views` the viewer sees, the list's
  `path`, and the open dialog and announcements.
  """
  @type t :: %{
          page: module(),
          columns: %{String.t() => String.t()},
          filters: %{String.t() => String.t()},
          state: ViewState.t(),
          views: GoodBase.Views.groups(),
          path: String.t(),
          can_manage?: boolean(),
          dialog: map() | nil,
          view_announcement: String.t() | nil,
          column_announcement: String.t() | nil
        }

  @doc "Attaches the hook for `page` (a `GoodBase.Views.Page`) and subscribes to its views."
  @spec attach(LiveView.Socket.t(), module(), keyword()) :: LiveView.Socket.t()
  def attach(socket, page, opts \\ []) do
    if LiveView.connected?(socket),
      do: Views.subscribe(socket.assigns.current_scope, page.key())

    config = %{
      page: page,
      path: Keyword.get(opts, :path),
      columns: Keyword.get(opts, :columns, %{}),
      filters: Keyword.get(opts, :filters, %{}),
      url_path: nil,
      query: %{}
    }

    socket
    |> LiveView.put_private(:saved_views, config)
    |> assign(:saved_views, nil)
    |> LiveView.attach_hook(:saved_views, :handle_params, &capture_url/3)
    |> LiveView.attach_hook(:saved_views, :handle_event, &handle_event/3)
    |> LiveView.attach_hook(:saved_views, :handle_info, &handle_info/2)
  end

  @doc """
  Loads the views and the URL's state into `@saved_views`, and replaces a
  URL that had to be repaired. Call it at the start of `handle_params/3`,
  and again when the page reloads for another reason (a permission change).
  """
  @spec load(LiveView.Socket.t()) :: LiveView.Socket.t()
  def load(socket) do
    config = socket.private.saved_views
    scope = socket.assigns.current_scope
    views = list_views(scope, config.page)
    state = ViewState.load(config.page, config.query, &fetch_view(scope, views, &1))
    previous = socket.assigns.saved_views || %{}

    saved_views = %{
      page: config.page,
      columns: config.columns,
      filters: config.filters,
      state: state,
      views: views,
      path: if(config.path, do: config.path.(socket), else: config.url_path),
      can_manage?: Authorization.can?(scope, "views:manage"),
      dialog: Map.get(previous, :dialog),
      view_announcement: Map.get(previous, :view_announcement),
      column_announcement: Map.get(previous, :column_announcement)
    }

    socket |> assign(:saved_views, saved_views) |> replace_url(state)
  end

  @doc """
  Patches the URL to the state after `changes` (see
  `GoodBaseWeb.ViewState.params/3`), for a page's own controls. A text-only
  change replaces the history entry, so typing doesn't fill Back.
  """
  @spec patch(LiveView.Socket.t(), keyword()) :: LiveView.Socket.t()
  def patch(socket, changes) do
    %{page: page, state: state, path: path} = socket.assigns.saved_views
    to = with_query(path, ViewState.params(page, state, changes))
    LiveView.push_patch(socket, to: to, replace: Keyword.keys(changes) == [:text])
  end

  @doc "The list's URL as it is shown, to come back to from a dialog."
  @spec url(t()) :: String.t()
  def url(saved_views), do: with_query(saved_views.path, saved_views.state.params)

  @doc "A column's label."
  @spec column_label(t(), String.t()) :: String.t()
  def column_label(saved_views, column), do: Map.get(saved_views.columns, column, column)

  @doc "The `sort` of `column`'s header (see `<.table>`), or nil when the page can't order by it."
  @spec sort(t(), String.t()) :: %{direction: :asc | :desc | nil, patch: String.t()} | nil
  def sort(saved_views, column) do
    case ViewState.sort_link(saved_views.page, saved_views.state, column) do
      {direction, params} -> %{direction: direction, patch: with_query(saved_views.path, params)}
      nil -> nil
    end
  end

  ## Hooks

  defp capture_url(_params, url, socket) do
    uri = URI.parse(url)

    config = %{
      socket.private.saved_views
      | url_path: uri.path,
        query: Query.decode(uri.query || "")
    }

    {:cont, LiveView.put_private(socket, :saved_views, config)}
  end

  defp handle_event(event, params, socket) when event in @events,
    do: {:halt, event(event, params, socket)}

  defp handle_event(_event, _params, socket), do: {:cont, socket}

  defp handle_info({:livefilter, :updated, params}, socket),
    do: {:halt, patch(socket, filters: params)}

  # A patch to the same URL runs the page's `handle_params/3` again, so the
  # list follows a view that changed.
  defp handle_info({:views_changed, key}, socket) do
    config = socket.private.saved_views

    if key == config.page.key() do
      to = with_query(config.url_path, config.query)
      {:halt, LiveView.push_patch(socket, to: to, replace: true)}
    else
      {:cont, socket}
    end
  end

  defp handle_info(_message, socket), do: {:cont, socket}

  ## Events

  defp event("toggle_column", %{"column" => column}, socket) when is_binary(column) do
    columns = socket.assigns.saved_views.state.columns

    columns =
      if column in columns, do: List.delete(columns, column), else: columns ++ [column]

    patch(socket, columns: columns)
  end

  defp event("move_column", %{"column" => column, "direction" => direction}, socket)
       when direction in ["up", "down"] do
    saved_views = socket.assigns.saved_views

    case move(saved_views.state.columns, column, direction) do
      {:ok, columns, index} ->
        label = column_label(saved_views, column)
        note = "#{label} moved to position #{index + 1} of #{length(columns)}."
        socket |> put_views(column_announcement: note) |> patch(columns: columns)

      :error ->
        socket
    end
  end

  defp event("reset_view", _params, socket), do: patch(socket, reset: true)

  defp event("view_text", params, socket) when is_map(params) do
    keys = Enum.map(socket.assigns.saved_views.page.text_params(), &elem(&1, 0))
    patch(socket, text: Map.take(params, keys))
  end

  defp event("save_view", _params, socket) do
    state = socket.assigns.saved_views.state

    with {:saved, id} <- state.view,
         {:ok, _view} <-
           Views.update_view(socket.assigns.current_scope, id, definition_attrs(state)) do
      socket |> LiveView.put_flash(:info, "View saved.") |> patch(reset: true)
    else
      {:built_in, _key} -> socket
      {:error, reason} -> LiveView.put_flash(socket, :error, view_error(reason))
    end
  end

  defp event("open_save_as", _params, socket) do
    form = view_form(%{"name" => "", "owner" => "personal"})
    put_views(socket, dialog: %{kind: :save_as, form: form})
  end

  # The context refuses an account view without `views:manage`, so a forged
  # owner changes nothing.
  defp event("save_view_as", %{"view" => %{"name" => name} = form}, socket)
       when is_binary(name) do
    saved_views = socket.assigns.saved_views

    attrs =
      saved_views.state
      |> definition_attrs()
      |> Map.merge(%{"name" => name, "owner" => Map.get(form, "owner", "personal")})

    case Views.create_view(socket.assigns.current_scope, saved_views.page.key(), attrs) do
      {:ok, view} ->
        socket
        |> put_views(dialog: nil)
        |> LiveView.put_flash(:info, "View saved.")
        |> patch(view: {:saved, view.id})

      {:error, reason} ->
        dialog_error(socket, reason)
    end
  end

  defp event("move_view", %{"id" => id, "direction" => direction}, socket)
       when direction in ["up", "down"] do
    %{views: views, page: page} = socket.assigns.saved_views

    with %{} = view <- find_view(views, id),
         owner = if(view.user_id, do: :personal, else: :account),
         {:ok, ids, index} <- move(Enum.map(views[owner], & &1.id), view.id, direction),
         {:ok, group} <-
           Views.reorder_views(socket.assigns.current_scope, page.key(), owner, ids) do
      note = "#{view.name} moved to position #{index + 1} of #{length(group)}."
      put_views(socket, views: Map.put(views, owner, group), view_announcement: note)
    else
      {:error, reason} -> LiveView.put_flash(socket, :error, view_error(reason))
      _missing -> socket
    end
  end

  defp event("rename_view", %{"id" => id}, socket) do
    case find_view(socket.assigns.saved_views.views, id) do
      nil -> socket
      view -> put_views(socket, dialog: %{kind: :rename, id: view.id, form: view_form(view)})
    end
  end

  defp event("save_rename", %{"view" => %{"name" => name}}, socket) when is_binary(name) do
    with %{kind: :rename, id: id} <- socket.assigns.saved_views.dialog do
      scope = socket.assigns.current_scope

      case Views.update_view(scope, id, %{"name" => name}) do
        {:ok, _view} ->
          socket
          |> put_views(dialog: nil, views: list_views(scope, socket.assigns.saved_views.page))
          |> LiveView.put_flash(:info, "View renamed.")

        {:error, reason} ->
          dialog_error(socket, reason)
      end
    else
      _no_rename -> socket
    end
  end

  # A view shared with the account asks first; a personal one goes at once.
  defp event("delete_view", %{"id" => id}, socket) do
    case find_view(socket.assigns.saved_views.views, id) do
      nil -> socket
      %{user_id: nil} = view -> put_views(socket, dialog: %{kind: :delete, view: view})
      view -> delete_view(socket, view)
    end
  end

  defp event("confirm_delete_view", _params, socket) do
    case socket.assigns.saved_views.dialog do
      %{kind: :delete, view: view} -> socket |> put_views(dialog: nil) |> delete_view(view)
      _other -> socket
    end
  end

  defp event("close_view_dialog", _params, socket), do: put_views(socket, dialog: nil)

  # Forged or malformed events end here.
  defp event(_event, _params, socket), do: socket

  # Deleting the open view shows the first built-in view, so the change
  # broadcast doesn't report the deleted view missing.
  defp delete_view(socket, view) do
    %{page: page, state: state} = saved_views = socket.assigns.saved_views

    case Views.delete_view(socket.assigns.current_scope, view.id) do
      {:ok, _view} when state.view == {:saved, view.id} ->
        default = {:built_in, hd(page.built_in_views()).key}

        socket
        |> LiveView.put_flash(:info, "View deleted.")
        |> LiveView.push_patch(
          to: with_query(saved_views.path, ViewState.params(page, state, view: default))
        )

      {:ok, _view} ->
        socket
        |> put_views(views: list_views(socket.assigns.current_scope, page))
        |> LiveView.put_flash(:info, "View deleted.")

      {:error, reason} ->
        LiveView.put_flash(socket, :error, view_error(reason))
    end
  end

  # A bad name stays in the dialog; any other failure closes it and says why.
  defp dialog_error(socket, %Ecto.Changeset{} = changeset) do
    dialog = socket.assigns.saved_views.dialog

    if dialog && Keyword.has_key?(changeset.errors, :name) do
      form = to_form(%{changeset | action: :insert}, as: :view)
      put_views(socket, dialog: %{dialog | form: form})
    else
      socket |> put_views(dialog: nil) |> LiveView.put_flash(:error, view_error(changeset))
    end
  end

  defp dialog_error(socket, reason),
    do: socket |> put_views(dialog: nil) |> LiveView.put_flash(:error, view_error(reason))

  defp view_error(%Ecto.Changeset{errors: [{field, error} | _rest]}),
    do: "The view could not be saved: #{field} #{translate_error(error)}."

  defp view_error(:forbidden), do: "Only admins can change views shared with everyone."
  defp view_error(:stale), do: "The views changed meanwhile. Try again."
  defp view_error(:not_found), do: "That view no longer exists."
  defp view_error(_reason), do: "You are not authorized to do that."

  ## Helpers

  defp put_views(socket, changes),
    do: assign(socket, :saved_views, Map.merge(socket.assigns.saved_views, Map.new(changes)))

  defp list_views(scope, page) do
    case Views.list_views(scope, page.key()) do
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
          LiveView.put_flash(
            socket,
            :error,
            "That view no longer exists, so the default view is shown."
          ),
        else: socket

    to = with_query(socket.private.saved_views.url_path, state.replace)
    LiveView.push_patch(socket, to: to, replace: true)
  end

  defp view_form(%{name: name}), do: view_form(%{"name" => name})
  defp view_form(params), do: to_form(params, as: :view)

  defp definition_attrs(state),
    do: state |> ViewState.definition() |> Map.new(fn {key, value} -> {to_string(key), value} end)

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

  defp with_query(path, params) when params == %{}, do: path
  defp with_query(path, params), do: path <> "?" <> URI.encode_query(params)

  ## Components

  @doc """
  Renders the Views menu, Save, Save as new view and Reset, Manage views
  and Columns in one bar, then a notice naming what an opened view left out.
  Ids start with `id`: `<id>-view-bar`, `<id>-views`, `<id>-manage-views`,
  `<id>-columns` and `<id>-view-dropped`.
  """
  attr :id, :string, required: true
  attr :views, :map, required: true, doc: "`@saved_views`"

  def bar(assigns) do
    %{views: saved_views, id: id} = assigns
    current = current_view(saved_views)

    assigns =
      assign(assigns,
        nav: nav(saved_views, id),
        name: view_name(saved_views, current),
        savable?: current != nil and (current.user_id != nil or saved_views.can_manage?),
        manageable:
          if(saved_views.can_manage?, do: saved_views.views.account, else: []) ++
            saved_views.views.personal,
        column_options:
          Enum.map(saved_views.page.columns(), &{&1, column_label(saved_views, &1)}),
        dropped: dropped_parts(saved_views)
      )

    ~H"""
    <.view_bar
      id={"#{@id}-view-bar"}
      name={@name}
      modified={@views.state.modified?}
      savable={@savable?}
    >
      <:views>
        <.view_nav
          id={"#{@id}-views"}
          built_in={@nav.built_in}
          account={@nav.account}
          personal={@nav.personal}
        />
      </:views>
      <:actions>
        <.manage_views
          id={"#{@id}-manage-views"}
          views={@manageable}
          announcement={@views.view_announcement}
        />
        <.column_picker
          id={"#{@id}-columns"}
          options={@column_options}
          columns={@views.state.columns}
          required={@views.page.required_columns()}
          announcement={@views.column_announcement}
        />
      </:actions>
    </.view_bar>
    <.notice :if={@dropped != []} id={"#{@id}-view-dropped"} kind="warning">
      Parts of this view no longer apply, so the list leaves them out: {Enum.join(@dropped, ", ")}.
    </.notice>
    """
  end

  @doc """
  The open dialog, if any: Save view (`save-view`), Rename view
  (`rename-view`) or the confirmation before deleting a shared view
  (`delete-view`). Render it once, outside the page's layout container.
  """
  attr :views, :map, required: true, doc: "`@saved_views`"

  def dialogs(assigns) do
    ~H"""
    <.save_view_dialog
      :if={match?(%{kind: :save_as}, @views.dialog)}
      id="save-view"
      form={@views.dialog.form}
      show_owner={@views.can_manage?}
    />
    <.save_view_dialog
      :if={match?(%{kind: :rename}, @views.dialog)}
      id="rename-view"
      form={@views.dialog.form}
      title="Rename view"
      submit_label="Rename"
      on_submit="save_rename"
    />
    <.delete_view_dialog
      :if={match?(%{kind: :delete}, @views.dialog)}
      id="delete-view"
      name={@views.dialog.view.name}
    />
    """
  end

  defp current_view(%{state: %{view: {:saved, id}}, views: views}), do: find_view(views, id)
  defp current_view(_saved_views), do: nil

  defp nav(%{page: page, state: state, views: views, path: path}, id) do
    item = fn view, key, label ->
      %{
        id: "#{id}-view-#{key}",
        label: label,
        patch: with_query(path, ViewState.params(page, state, view: view)),
        current: state.view == view
      }
    end

    %{
      built_in: for(v <- page.built_in_views(), do: item.({:built_in, v.key}, v.key, v.label)),
      account: for(v <- views.account, do: item.({:saved, v.id}, v.id, v.name)),
      personal: for(v <- views.personal, do: item.({:saved, v.id}, v.id, v.name))
    }
  end

  defp view_name(_saved_views, %{name: name}), do: name

  defp view_name(%{page: page, state: state}, nil) do
    key = with {:built_in, key} <- state.view, do: key
    Enum.find_value(page.built_in_views(), "All", &(&1.key == key && &1.label))
  end

  defp dropped_parts(%{state: %{dropped: nil}}), do: []

  defp dropped_parts(%{state: %{dropped: dropped}} = saved_views) do
    Enum.map(dropped.filters, &"the #{Map.get(saved_views.filters, &1, &1)} filter") ++
      Enum.map(dropped.columns, &"the “#{&1}” column") ++
      Enum.map(dropped.repaired, fn
        :columns -> "the column order"
        :sort -> "the sort order"
      end)
  end
end

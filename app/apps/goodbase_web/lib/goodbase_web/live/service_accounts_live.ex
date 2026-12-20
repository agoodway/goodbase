defmodule GoodBaseWeb.ServiceAccountsLive do
  @moduledoc """
  The account's service accounts, and the permissions and credentials of each.

  Needs `service_accounts:view`. Creating, editing, suspending and revoking a
  service account, and creating and revoking its credentials, need
  `service_accounts:manage`. Changing its permissions and resuming it also need
  `service_accounts:delegate`. Controls follow `current_scope`; the context
  functions check again on every action.

  A new credential's secret is rendered once, right after it is created. It is a
  temporary assign, so the process forgets it as soon as it is sent.

  The page is refused while the session impersonates: what is made here would
  outlive the impersonation.
  """
  use GoodBaseWeb, :live_view

  import GoodBaseWeb.ServiceAccountCredentialComponent,
    only: [credential_form: 1, credentials_table: 1, secret_dialog: 1]

  import GoodBaseWeb.ServiceAccountFormComponent,
    only: [lifecycle_form: 1, lifecycle_label: 1, service_form: 1]

  import GoodBaseWeb.ServiceAccountPermissionsComponent,
    only: [permissions_form: 1, permissions_table: 1]

  alias GoodBase.{Authorization, ServiceAccounts, StorableText}
  alias GoodBase.Authorization.Catalog
  alias GoodBase.ServiceAccounts.Credentials
  alias GoodBaseWeb.{Format, LiveFilterParams}
  alias GoodBaseWeb.ServiceAccountCredentialComponent
  alias GoodBaseWeb.ServiceAccountPermissionsComponent

  on_mount {GoodBaseWeb.UserAuth, :refuse_while_impersonating}
  on_mount {GoodBaseWeb.UserAuth, {:require_permission, "service_accounts:view"}}

  @page_size 50
  @lifecycle ~w(suspend resume revoke)
  @default_expiry "90"

  @impl true
  def mount(_params, _session, socket) do
    path = ~p"/dashboard/accounts/#{socket.assigns.current_account.slug}/service-accounts"

    {:ok,
     socket
     |> assign(
       active_nav: :service_accounts,
       page_title: "Service accounts",
       breadcrumbs: [%{label: "Service accounts"}],
       index_path: path,
       service_path: nil,
       service_id: nil,
       service: nil,
       credentials: [],
       loaded: 0,
       next_cursor: nil
     )
     |> close_dialogs()
     |> stream(:services, []), temporary_assigns: [secret: nil]}
  end

  defp close_dialogs(socket) do
    assign(socket,
      form: nil,
      form_error: nil,
      conflict: nil,
      selected: [],
      widening: [],
      kind: :api_key,
      scopes: [],
      missing: [],
      lifecycle: nil,
      revoking_key: nil,
      created: nil,
      secret: nil
    )
  end

  @impl true
  def handle_params(params, _url, socket) do
    id = params["id"]
    path = if id, do: "#{socket.assigns.index_path}/#{id}"
    action = socket.assigns.live_action

    socket = socket |> close_dialogs() |> assign(service_id: id, service_path: path, service: nil)

    loaded(socket, fn socket ->
      case allowed(socket, action) do
        :ok -> open(socket, action)
        {:error, reason} -> leave(socket, reason)
      end
    end)
    |> then(&{:noreply, &1})
  end

  @doc false
  # Called by `GoodBaseWeb.UserAuth` once `current_scope` was reloaded, which
  # also happens after each change to a service account of this account. An open
  # form keeps what was typed and the version it opened with.
  @spec permissions_changed(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def permissions_changed(socket) do
    loaded(socket, fn socket ->
      case still_allowed(socket) do
        :ok -> refresh_dialogs(socket)
        {:error, reason} -> leave(socket, reason)
      end
    end)
  end

  # A credential that was just created exists whatever changed since: keep its
  # secret on screen.
  defp still_allowed(%{assigns: %{created: %{}}}), do: :ok
  defp still_allowed(socket), do: allowed(socket, socket.assigns.live_action)

  defp refresh_dialogs(%{assigns: %{live_action: :permissions, form: %{}}} = socket),
    do: select_permissions(socket, socket.assigns.selected)

  defp refresh_dialogs(%{assigns: %{live_action: :new_credential, form: %{}}} = socket),
    do: assign(socket, :missing, missing_permissions(socket))

  defp refresh_dialogs(%{assigns: %{live_action: :show}} = socket) do
    %{lifecycle: lifecycle, revoking_key: key} = socket.assigns

    socket =
      if lifecycle && lifecycle not in lifecycle_actions(socket.assigns),
        do: assign(socket, lifecycle: nil, form: nil, form_error: nil),
        else: socket

    if key && not manage?(socket.assigns.current_scope),
      do: assign(socket, :revoking_key, nil),
      else: socket
  end

  defp refresh_dialogs(socket), do: socket

  ## Loading

  defp loaded(socket, fun \\ &Function.identity/1) do
    case load(socket) do
      {:ok, socket} -> socket |> assign_title(socket.assigns.live_action) |> fun.()
      {:error, reason} -> leave(socket, reason)
    end
  end

  defp load(%{assigns: %{service_id: nil}} = socket) do
    count = max(socket.assigns.loaded, @page_size)

    with {:ok, page} <- list_first(socket.assigns.current_scope, count, nil) do
      {:ok, put_page(socket, page, reset: true)}
    end
  end

  defp load(%{assigns: %{service_id: id, current_scope: scope}} = socket) do
    with {:ok, service} <- ServiceAccounts.fetch(scope, id),
         {:ok, credentials} <- Credentials.list_credentials(scope, id) do
      {:ok, assign(socket, service: service, credentials: credentials)}
    end
  end

  # The first `count` rows, so a refresh keeps every row on screen. One call
  # returns at most 100.
  defp list_first(scope, count, cursor) do
    limit = min(count, 100)

    with {:ok, page} <- ServiceAccounts.list(scope, limit: limit, after: cursor),
         {:ok, rest} <- list_rest(scope, count - limit, page.next_cursor),
         do: {:ok, %{rest | entries: page.entries ++ rest.entries}}
  end

  defp list_rest(_scope, count, cursor) when count == 0 or is_nil(cursor),
    do: {:ok, %{entries: [], next_cursor: cursor}}

  defp list_rest(scope, count, cursor), do: list_first(scope, count, cursor)

  defp put_page(socket, page, opts) do
    before = if opts[:reset], do: 0, else: socket.assigns.loaded

    socket
    |> assign(loaded: before + length(page.entries), next_cursor: page.next_cursor)
    |> stream(:services, page.entries, opts)
  end

  ## Dialogs opened by the URL

  defp allowed(_socket, action) when action in [:index, :show], do: :ok

  defp allowed(%{assigns: %{service: service, current_scope: scope}}, action) do
    cond do
      not manage?(scope) ->
        {:error, :unauthorized}

      action == :new ->
        :ok

      action == :permissions and not delegate?(scope) ->
        {:error, :unauthorized}

      service.status == :revoked ->
        {:error, :invalid_transition}

      action == :new_credential and service.status != :active ->
        {:error, :service_account_inactive}

      true ->
        :ok
    end
  end

  defp open(socket, :new), do: assign(socket, :form, service_form_data(%{}))

  defp open(socket, :edit) do
    %{service: service} = socket.assigns

    params = %{"name" => service.name, "purpose" => service.purpose}
    assign(socket, :form, service_form_data(Map.merge(params, version(service))))
  end

  defp open(socket, :permissions) do
    %{service: service} = socket.assigns

    socket
    |> assign(:form, to_form(version(service), as: :permissions))
    |> select_permissions(service.assigned_permissions)
  end

  defp open(socket, :new_credential) do
    assign(socket,
      form: credential_form_data(%{"expires_in" => @default_expiry}),
      scopes: ["api:read"],
      missing: missing_permissions(socket)
    )
  end

  defp open(socket, _action), do: socket

  defp version(service), do: %{"lock_version" => to_string(service.lock_version)}

  defp service_form_data(params, errors \\ []),
    do: to_form(params, as: :service_account, errors: errors)

  defp credential_form_data(params, errors \\ []),
    do: to_form(params, as: :credential, errors: errors)

  defp assign_title(socket, action) do
    %{index_path: index, service_path: path, service: service} = socket.assigns

    {title, trail} =
      case action do
        :index -> {"Service accounts", []}
        :new -> {"New service account", []}
        :show -> {service.name, []}
        :edit -> {"Edit service account", [%{label: service.name, to: path}]}
        :permissions -> {"Change permissions", [%{label: service.name, to: path}]}
        :new_credential -> {"New credential", [%{label: service.name, to: path}]}
      end

    breadcrumbs =
      if action == :index,
        do: [%{label: title}],
        else: [%{label: "Service accounts", to: index}] ++ trail ++ [%{label: title}]

    assign(socket, page_title: title, breadcrumbs: breadcrumbs)
  end

  defp select_permissions(socket, names) do
    %{current_scope: scope, service: service} = socket.assigns
    offered = ServiceAccountPermissionsComponent.offered_names(scope)
    selected = Enum.filter(offered, &(&1 in names))
    external = ServiceAccounts.external_permissions()

    # Credentials never get a permission offered for background work only.
    added =
      Enum.filter(selected -- service.assigned_permissions, &MapSet.member?(external, &1))

    widening =
      if added != [] and Credentials.active_credentials?(service.account_id, service.id),
        do: added,
        else: []

    assign(socket, selected: selected, widening: widening)
  end

  # What the member lacks to create a credential. `GoodBase.ServiceAccounts.Credentials`
  # applies the same rule to the current rows.
  defp missing_permissions(%{assigns: %{current_scope: %{owner?: true}}}), do: []

  defp missing_permissions(%{assigns: %{current_scope: scope, service: service}}) do
    catalog = Catalog.names()

    Enum.filter(service.assigned_permissions, fn name ->
      MapSet.member?(catalog, name) and not MapSet.member?(scope.granted_permissions, name)
    end)
  end

  ## Creating and editing

  @impl true
  def handle_event("change_service", %{"service_account" => %{} = params}, socket)
      when is_struct(socket.assigns.form) and socket.assigns.live_action in [:new, :edit] do
    {:noreply, assign(socket, :form, params |> strings() |> service_form_data())}
  end

  def handle_event("save_service", %{"service_account" => %{} = params}, socket)
      when is_struct(socket.assigns.form) and socket.assigns.live_action in [:new, :edit] do
    params = strings(params)

    case save_service(socket, socket.assigns.live_action, params) do
      {:ok, message, service} ->
        {:noreply,
         socket
         |> put_flash(:info, message)
         |> push_patch(to: "#{socket.assigns.index_path}/#{service.id}")}

      {:error, errors} when is_list(errors) ->
        {:noreply, assign(socket, form: service_form_data(params, errors), form_error: nil)}

      {:error, :stale} ->
        {:noreply,
         conflicted(socket, fn socket, version ->
           assign(socket, :form, params |> Map.merge(version) |> service_form_data())
         end)}

      {:error, reason} ->
        {:noreply, leave(socket, reason)}
    end
  end

  def handle_event("change_permissions", %{"permissions" => %{} = params}, socket)
      when is_struct(socket.assigns.form) and socket.assigns.live_action == :permissions do
    {:noreply,
     socket
     |> assign(form: to_form(strings(params), as: :permissions), form_error: nil)
     |> select_permissions(string_list(params["names"]))}
  end

  def handle_event("save_permissions", %{"permissions" => %{} = params}, socket)
      when is_struct(socket.assigns.form) and socket.assigns.live_action == :permissions do
    names = string_list(params["names"])
    params = strings(params)
    %{current_scope: scope, service_id: id} = socket.assigns

    result =
      with {:ok, opts} <- change_options(params),
           do: ServiceAccounts.replace_permissions(scope, id, names, opts)

    case result do
      {:ok, _service} ->
        {:noreply, socket |> put_flash(:info, "Permissions saved.") |> close()}

      {:error, errors} when is_list(errors) ->
        {:noreply,
         socket
         |> assign(form: to_form(params, as: :permissions, errors: errors), form_error: nil)
         |> select_permissions(names)}

      {:error, :stale} ->
        {:noreply,
         conflicted(socket, fn socket, version ->
           socket
           |> assign(:form, to_form(Map.merge(params, version), as: :permissions))
           |> select_permissions(names)
         end)}

      {:error, :unauthorized} ->
        {:noreply,
         socket
         |> assign(:form, to_form(params, as: :permissions))
         |> select_permissions(names)
         |> assign(
           :form_error,
           "You can only give permissions you hold yourself, and need permission to " <>
             "manage and delegate to service accounts."
         )}

      {:error, reason} ->
        {:noreply, leave(socket, reason)}
    end
  end

  ## Suspending, resuming and revoking

  def handle_event("ask_lifecycle", %{"action" => action}, socket)
      when action in @lifecycle and socket.assigns.live_action == :show do
    if action in lifecycle_actions(socket.assigns) do
      form = to_form(version(socket.assigns.service), as: :lifecycle)
      {:noreply, assign(socket, lifecycle: action, form: form, form_error: nil)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("change_lifecycle", %{"lifecycle" => %{} = params}, socket)
      when is_binary(socket.assigns.lifecycle) do
    {:noreply, assign(socket, :form, to_form(strings(params), as: :lifecycle))}
  end

  def handle_event("save_lifecycle", %{"lifecycle" => %{} = params}, socket)
      when is_binary(socket.assigns.lifecycle) do
    params = strings(params)
    %{current_scope: scope, service_id: id, lifecycle: action} = socket.assigns

    result =
      with {:ok, opts} <- change_options(params), do: change_status(action, scope, id, opts)

    case result do
      {:ok, _service} ->
        {:noreply, socket |> close_dialogs() |> loaded() |> put_flash(:info, done(action))}

      {:error, errors} when is_list(errors) ->
        form = to_form(params, as: :lifecycle, errors: errors)
        {:noreply, assign(socket, form: form, form_error: nil)}

      {:error, :unauthorized} ->
        form = to_form(params, as: :lifecycle)
        {:noreply, assign(socket, form: form, form_error: lifecycle_refusal(action))}

      {:error, {:permissions_not_offered, names}} ->
        form = to_form(params, as: :lifecycle)

        message =
          "Service accounts may no longer hold #{Enum.join(names, ", ")}. " <>
            "Edit its permissions first, then resume it."

        {:noreply, assign(socket, form: form, form_error: message)}

      {:error, reason} ->
        {:noreply,
         socket |> close_dialogs() |> loaded() |> put_flash(:error, error_message(reason))}
    end
  end

  def handle_event("cancel", _params, socket) when socket.assigns.live_action == :show,
    do: {:noreply, close_dialogs(socket)}

  ## Credentials

  def handle_event("change_credential", %{"credential" => %{} = params}, socket)
      when is_struct(socket.assigns.form) and socket.assigns.live_action == :new_credential do
    case pick_kind(socket, params["kind"]) do
      {:error, :oauth_off} ->
        {:noreply, oauth_turned_off(socket, strings(params), string_list(params["scopes"]))}

      picked ->
        kind =
          with {:error, _errors} <- picked, do: socket.assigns.kind, else: ({:ok, kind} -> kind)

        {:noreply,
         assign(socket,
           form: params |> strings() |> offered_expiry(kind) |> credential_form_data(),
           kind: kind,
           scopes: string_list(params["scopes"])
         )}
    end
  end

  # Once a credential is made `form` is nil, so a repeated submit makes no second one.
  def handle_event("save_credential", %{"credential" => %{} = params}, socket)
      when is_struct(socket.assigns.form) and socket.assigns.live_action == :new_credential do
    scopes = string_list(params["scopes"])
    picked = pick_kind(socket, params["kind"])
    params = strings(params)
    socket = with {:ok, kind} <- picked, do: assign(socket, :kind, kind), else: (_ -> socket)

    case create_credential(socket, picked, params, scopes) do
      {:ok, credential, secret} ->
        created =
          ServiceAccountCredentialComponent.created(
            credential,
            socket.assigns.current_account.slug
          )

        {:noreply,
         socket
         |> close_dialogs()
         |> loaded()
         |> assign(created: created, secret: secret)}

      {:error, errors} when is_list(errors) ->
        {:noreply,
         assign(socket,
           form: credential_form_data(params, errors),
           scopes: scopes,
           form_error: nil
         )}

      {:error, :oauth_off} ->
        {:noreply, oauth_turned_off(socket, params, scopes)}

      {:error, reason} when reason in [:unauthorized, :credential_limit] ->
        {:noreply,
         assign(socket,
           form: credential_form_data(params),
           scopes: scopes,
           form_error: error_message({:create_credential, reason})
         )}

      {:error, reason} ->
        {:noreply, leave(socket, reason)}
    end
  end

  def handle_event("ask_revoke_key", %{"id" => id}, socket)
      when is_binary(id) and socket.assigns.live_action == :show do
    key = Enum.find(socket.assigns.credentials, &(&1.id == id))
    allowed? = manage?(socket.assigns.current_scope)
    {:noreply, assign(socket, :revoking_key, if(allowed?, do: key))}
  end

  def handle_event("revoke_key", %{"id" => id}, socket)
      when is_binary(id) and is_binary(socket.assigns.service_id) do
    %{current_scope: scope, service_id: service_id} = socket.assigns
    socket = assign(socket, :revoking_key, nil)

    case Credentials.revoke_credential(scope, service_id, id) do
      {:ok, %{kind: kind}} ->
        message = "#{ServiceAccountCredentialComponent.kind_label(kind)} revoked."
        {:noreply, socket |> loaded() |> put_flash(:info, message)}

      {:error, :not_found} ->
        {:noreply, socket |> loaded() |> put_flash(:error, "Credential not found.")}

      {:error, reason} ->
        {:noreply, socket |> loaded() |> put_flash(:error, error_message(reason))}
    end
  end

  ## The list

  def handle_event("load_more", _params, socket)
      when is_binary(socket.assigns.next_cursor) and is_nil(socket.assigns.service_id) do
    %{current_scope: scope, next_cursor: cursor} = socket.assigns

    case ServiceAccounts.list(scope, limit: @page_size, after: cursor) do
      {:ok, page} -> {:noreply, put_page(socket, page, [])}
      {:error, reason} -> {:noreply, leave(socket, reason)}
    end
  end

  # Forged or malformed events end here.
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp save_service(socket, :new, params) do
    with {:ok, service} <-
           field_errors(ServiceAccounts.create(socket.assigns.current_scope, descriptive(params))) do
      {:ok, "Service account created. Give it permissions, then create a credential.", service}
    end
  end

  defp save_service(socket, :edit, params) do
    %{current_scope: scope, service_id: id} = socket.assigns

    with {:ok, opts} <- change_options(params),
         {:ok, service} <-
           field_errors(ServiceAccounts.update(scope, id, descriptive(params), opts)) do
      {:ok, "Service account saved.", service}
    end
  end

  defp descriptive(params),
    do: %{name: params["name"], purpose: params["purpose"]}

  # The form sends no kind while only API keys are offered. It then means the one
  # the form was last shown with, which OAuth being turned off may have ended.
  defp pick_kind(socket, choice) do
    choice = choice || to_string(socket.assigns.kind)

    case ServiceAccountCredentialComponent.kind(choice) do
      {:ok, kind} -> {:ok, kind}
      :error when choice == "oauth_client" -> {:error, :oauth_off}
      :error -> {:error, [kind: {"pick one of the choices", []}]}
    end
  end

  defp oauth_turned_off(socket, params, scopes) do
    assign(socket,
      form: params |> offered_expiry(:api_key) |> credential_form_data(),
      kind: :api_key,
      scopes: scopes,
      form_error: "OAuth clients are turned off. Create an API key instead."
    )
  end

  defp offered_expiry(params, kind) do
    if ServiceAccountCredentialComponent.expiry_offered?(kind, params["expires_in"]),
      do: params,
      else: Map.put(params, "expires_in", @default_expiry)
  end

  defp create_credential(_socket, {:error, _reason} = refused, _params, _scopes), do: refused

  defp create_credential(socket, {:ok, kind}, params, scopes) do
    %{current_scope: scope, service_id: id} = socket.assigns

    case ServiceAccountCredentialComponent.expires_at(kind, params["expires_in"]) do
      {:ok, expires_at} ->
        attrs = %{name: params["name"], scopes: scopes, expires_at: expires_at}
        field_errors(create(kind, scope, id, attrs))

      :error ->
        {:error, [expires_in: {"pick one of the choices", []}]}
    end
  end

  defp create(:api_key, scope, id, attrs), do: Credentials.create_api_key(scope, id, attrs)

  defp create(:oauth_client, scope, id, attrs),
    do: Credentials.create_oauth_client(scope, id, attrs)

  defp change_status("suspend", scope, id, opts), do: ServiceAccounts.suspend(scope, id, opts)
  defp change_status("resume", scope, id, opts), do: ServiceAccounts.resume(scope, id, opts)
  defp change_status("revoke", scope, id, opts), do: ServiceAccounts.revoke(scope, id, opts)

  defp field_errors({:error, %Ecto.Changeset{errors: errors}}), do: {:error, errors}
  defp field_errors(result), do: result

  # An unreadable version cannot be the one the form opened with, so it is stale.
  defp change_options(params) do
    reason = String.trim(params["reason"] || "")

    cond do
      reason == "" ->
        {:error, [reason: {"can't be blank", []}]}

      not StorableText.fits?(reason, 200) ->
        {:error, [reason: {"is too long", []}]}

      not StorableText.storable?(reason) ->
        {:error, [reason: {"has characters that cannot be stored", []}]}

      true ->
        case Integer.parse(params["lock_version"] || "") do
          {version, ""} when version > 0 -> {:ok, [lock_version: version, reason: reason]}
          _ -> {:error, :stale}
        end
    end
  end

  defp strings(params), do: LiveFilterParams.string_params(params)

  defp string_list(list) when is_list(list),
    do: list |> Enum.filter(&is_binary/1) |> Enum.reject(&(&1 == ""))

  defp string_list(_other), do: []

  # Keeps a refused form open beside what is stored now. `put_form` gets the
  # version of that, so saving again replaces only what the member was shown.
  defp conflicted(socket, put_form) do
    loaded(socket, fn %{assigns: %{service: service}} = socket ->
      case allowed(socket, socket.assigns.live_action) do
        :ok -> socket |> assign(conflict: service, form_error: nil) |> put_form.(version(service))
        {:error, reason} -> leave(socket, reason)
      end
    end)
  end

  defp close(socket), do: push_patch(socket, to: socket.assigns.service_path)

  defp leave(socket, reason) do
    socket = put_flash(socket, :error, error_message(reason))

    %{service: service, service_path: path, index_path: index, live_action: action} =
      socket.assigns

    cond do
      reason == :not_found ->
        push_patch(socket, to: index)

      service && action != :show ->
        push_patch(socket, to: path)

      action == :new ->
        push_patch(socket, to: index)

      true ->
        push_navigate(socket, to: ~p"/dashboard/accounts/#{socket.assigns.current_account.slug}")
    end
  end

  defp done("suspend"), do: "Service account suspended."
  defp done("resume"), do: "Service account resumed."
  defp done("revoke"), do: "Service account revoked."

  defp lifecycle_refusal("resume") do
    "You are not authorized to resume this service account. You need permission to manage and " <>
      "delegate to service accounts, and must hold every permission it has."
  end

  defp lifecycle_refusal(_action), do: error_message(:unauthorized)

  defp error_message(:unauthorized), do: "You are not authorized to do that."
  defp error_message(:not_found), do: "Service account not found."

  defp error_message(:stale),
    do: "This service account changed since you opened the form. Check it and try again."

  defp error_message(:invalid_transition),
    do: "That is no longer possible: the service account's status has changed."

  defp error_message(:service_account_inactive),
    do: "Only an active service account can get a new credential."

  defp error_message({:create_credential, :unauthorized}) do
    "You are not authorized to create this credential. You need permission to manage service " <>
      "accounts, and must hold every permission this one has. Ask an owner to create it."
  end

  defp error_message({:create_credential, :credential_limit}),
    do: "This service account has as many active credentials as it may have. Revoke one first."

  defp error_message(_reason), do: "The change could not be saved. Try again."

  defp manage?(scope), do: Authorization.can?(scope, "service_accounts:manage")
  defp delegate?(scope), do: Authorization.can?(scope, "service_accounts:delegate")

  defp lifecycle_actions(%{service: service, current_scope: scope}) do
    cond do
      not manage?(scope) -> []
      service.status == :active -> ["suspend", "revoke"]
      service.status == :suspended and delegate?(scope) -> ["resume", "revoke"]
      service.status == :suspended -> ["revoke"]
      true -> []
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.service_page
      :if={@service}
      service={@service}
      credentials={@credentials}
      scope={@current_scope}
      path={@service_path}
      actions={lifecycle_actions(assigns)}
    />
    <.index_page
      :if={!@service}
      services={@streams.services}
      empty={@loaded == 0}
      more={@next_cursor != nil}
      scope={@current_scope}
      path={@index_path}
    />

    <.editor_dialog
      :if={@form && @live_action in [:new, :edit]}
      id="service-account-modal"
      title={@page_title}
      on_cancel={JS.patch(@service_path || @index_path)}
    >
      <.service_form
        form={@form}
        editing={@live_action == :edit}
        conflict={@conflict}
        error={@form_error}
        patch={@service_path || @index_path}
      />
    </.editor_dialog>

    <.editor_dialog
      :if={@form && @service && @live_action == :permissions}
      id="service-account-permissions-modal"
      title={@page_title}
      on_cancel={JS.patch(@service_path)}
    >
      <.permissions_form
        form={@form}
        scope={@current_scope}
        service={@service}
        selected={@selected}
        widening={@widening}
        conflict={@conflict}
        error={@form_error}
        patch={@service_path}
      />
    </.editor_dialog>

    <.editor_dialog
      :if={@form && @service && @lifecycle}
      id="service-account-lifecycle-modal"
      title={"#{lifecycle_label(@lifecycle)} service account"}
      on_cancel="cancel"
      size="sm"
    >
      <.lifecycle_form form={@form} action={@lifecycle} service={@service} error={@form_error} />
    </.editor_dialog>

    <.editor_dialog
      :if={@form && @live_action == :new_credential}
      id="service-account-key-modal"
      title={@page_title}
      on_cancel={JS.patch(@service_path)}
    >
      <.credential_form
        kind={@kind}
        form={@form}
        scopes={@scopes}
        missing={@missing}
        error={@form_error}
        patch={@service_path}
      />
    </.editor_dialog>

    <.secret_dialog :if={@created} created={@created} secret={@secret} patch={@service_path} />

    <.confirm_dialog
      :if={@revoking_key}
      id="revoke-service-key"
      title={"Revoke #{ServiceAccountCredentialComponent.kind_label(@revoking_key.kind)}"}
      confirm_label={if @revoking_key.kind == :oauth_client, do: "Revoke client", else: "Revoke key"}
      on_confirm={JS.push("revoke_key", value: %{id: @revoking_key.id})}
      on_cancel="cancel"
    >
      Anything using <strong class="wrap-anywhere">{@revoking_key.name}</strong>
      stops working at once<span :if={@revoking_key.kind == :oauth_client}>, and so do the access
      tokens it already has</span>. This cannot be undone.
    </.confirm_dialog>
    """
  end

  attr :services, :any, required: true
  attr :empty, :boolean, required: true
  attr :more, :boolean, required: true
  attr :scope, :map, required: true
  attr :path, :string, required: true

  defp index_page(assigns) do
    ~H"""
    <div id="service-accounts-page" class="space-y-6">
      <.header icon="hero-cpu-chip">
        Service accounts
        <:subtitle>
          Identities for scripts and services. They keep working when the person who made them
          leaves.
        </:subtitle>
        <:actions :if={manage?(@scope)}>
          <.button
            id="new-service-account"
            patch={"#{@path}/new"}
            variant="primary"
            size="sm"
            icon="hero-plus-mini"
          >
            New service account
          </.button>
        </:actions>
      </.header>

      <.table id="service-accounts" rows={@services} empty={@empty}>
        <:empty_state>
          <.empty_state
            id="service-accounts-empty"
            icon="hero-cpu-chip"
            title="No service accounts yet"
          >
            Create one to call the API from a script or service with its own permissions and credentials.
            <:actions :if={manage?(@scope)}>
              <.button patch={"#{@path}/new"} variant="primary" size="sm">
                New service account
              </.button>
            </:actions>
          </.empty_state>
        </:empty_state>
        <:col :let={{_id, service}} label="Name">
          <span class="min-w-0 text-right wrap-anywhere md:text-left">
            <.text_link id={"open-service-account-#{service.id}"} patch={"#{@path}/#{service.id}"}>
              {service.name}
            </.text_link>
          </span>
        </:col>
        <:col :let={{_id, service}} label="Purpose">
          <span class="min-w-0 text-right wrap-anywhere md:text-left text-muted">{service.purpose}</span>
        </:col>
        <:col :let={{_id, service}} label="Status"><.service_status service={service} /></:col>
        <:col :let={{_id, service}} label="Permissions">
          <span class="font-mono">{length(service.assigned_permissions)}</span>
        </:col>
        <:col :let={{_id, service}} label="Created">
          <span class="font-mono text-xs">{Format.timestamp(service.inserted_at)}</span>
        </:col>
      </.table>
      <.load_more :if={@more} id="service-accounts-more" phx-click="load_more" />
    </div>
    """
  end

  attr :service, :map, required: true
  attr :credentials, :list, required: true
  attr :scope, :map, required: true
  attr :path, :string, required: true
  attr :actions, :list, required: true

  defp service_page(assigns) do
    live? = assigns.service.status != :revoked
    manage? = manage?(assigns.scope)

    assigns =
      assign(assigns,
        can_manage?: manage?,
        can_edit?: live? and manage?,
        can_delegate?: live? and manage? and delegate?(assigns.scope)
      )

    ~H"""
    <div id="service-account-page" class="space-y-6">
      <.header icon="hero-cpu-chip">
        <span id="service-account-name" class="wrap-anywhere">{@service.name}</span>
        <:subtitle><span class="wrap-anywhere">{@service.purpose}</span></:subtitle>
        <:actions>
          <.button
            :if={@can_edit?}
            id="edit-service-account"
            patch={"#{@path}/edit"}
            size="sm"
            icon="hero-pencil-square-mini"
          >
            Edit
          </.button>
          <.button
            :for={action <- @actions}
            id={"#{action}-service-account"}
            type="button"
            variant="ghost"
            size="sm"
            phx-click={JS.push("ask_lifecycle", value: %{action: action})}
          >
            {lifecycle_label(action)}
          </.button>
        </:actions>
      </.header>

      <.notice :if={@service.status == :suspended} id="service-account-suspended" kind="warning">
        Suspended. Its credentials are paused and none of its permissions are in effect.
      </.notice>
      <.notice :if={@service.status == :revoked} id="service-account-revoked" kind="error">
        Revoked for good. Its credentials no longer work and it cannot be changed.
      </.notice>

      <.panel id="service-account-details" title="Details" icon="hero-cpu-chip">
        <.list>
          <:item title="Status"><.service_status service={@service} /></:item>
          <:item title="ID"><code>{@service.id}</code></:item>
          <:item title="Created"><code>{Format.timestamp(@service.inserted_at)}</code></:item>
          <:item title="Last changed"><code>{Format.timestamp(@service.updated_at)}</code></:item>
          <:item title="Reason for last change">{@service.reason}</:item>
        </.list>
      </.panel>

      <section id="service-account-permissions-section" class="space-y-3">
        <.header>
          Permissions
          <:subtitle>
            What its credentials may use, and what background work the installation runs as it may use.
          </:subtitle>
          <:actions :if={@can_delegate?}>
            <.button
              id="change-service-account-permissions"
              patch={"#{@path}/permissions"}
              size="sm"
              icon="hero-shield-check-mini"
            >
              Change permissions
            </.button>
          </:actions>
        </.header>
        <.permissions_table service={@service} />
      </section>

      <section id="service-account-keys-section" class="space-y-3">
        <.header>
          Credentials
          <:subtitle>
            Each API key or OAuth client acts as this service account.
            <.text_link href={~p"/api/v1/docs"}>API reference</.text_link>
          </:subtitle>
          <:actions :if={@can_manage? and @service.status == :active}>
            <.button
              id="new-service-account-key"
              patch={"#{@path}/credentials/new"}
              variant="primary"
              size="sm"
              icon="hero-plus-mini"
            >
              New credential
            </.button>
          </:actions>
        </.header>
        <.credentials_table service={@service} credentials={@credentials} can_manage={@can_manage?} />
      </section>
    </div>
    """
  end

  attr :service, :map, required: true

  defp service_status(assigns) do
    ~H"""
    <.status_badge kind={status_kind(@service.status)}>
      {@service.status |> to_string() |> String.capitalize()}
    </.status_badge>
    """
  end

  defp status_kind(:active), do: "primary"
  defp status_kind(:suspended), do: "neutral"
  defp status_kind(:revoked), do: "error"
end

defmodule GoodBaseWeb.Webhooks.EndpointsLive do
  @moduledoc """
  The account's webhook endpoints. Needs `webhooks:view`; adding an endpoint
  needs `webhooks:manage`. A new endpoint's signing secret is shown once,
  right after it is created.
  """
  use GoodBaseWeb, :live_view

  import GoodBaseWeb.Webhooks.Components

  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization
  alias GoodBase.Webhooks
  alias GoodBase.Webhooks.Endpoint
  alias GoodBaseWeb.Format

  on_mount {GoodBaseWeb.UserAuth, {:require_permission, "webhooks:view"}}

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope

    {:ok,
     assign(socket,
       active_nav: :webhooks,
       new_endpoint: nil,
       can_manage?: Authorization.can?(scope, "webhooks:manage"),
       impersonating?: Scope.impersonating?(scope),
       base_path: ~p"/dashboard/accounts/#{socket.assigns.current_account.slug}/webhooks"
     )}
  end

  @impl true
  def handle_params(_params, _url, socket) do
    {:ok, endpoints} = Webhooks.list_endpoints(socket.assigns.current_scope)
    socket = assign(socket, endpoints: endpoints)

    case socket.assigns.live_action do
      :index ->
        {:noreply, assign(socket, page_title: "Webhooks", breadcrumbs: [%{label: "Webhooks"}])}

      :new ->
        {:noreply,
         assign(socket,
           page_title: "Add endpoint",
           breadcrumbs: [
             %{label: "Webhooks", to: socket.assigns.base_path},
             %{label: "Add endpoint"}
           ],
           form: to_form(Webhooks.change_endpoint(%Endpoint{}, %{}), as: :endpoint),
           selected: []
         )}
    end
  end

  @impl true
  def handle_event("validate", %{"endpoint" => params}, socket) when is_map(params) do
    types = checked_types(params)

    changeset =
      %Endpoint{}
      |> Webhooks.change_endpoint(Map.put(params, "event_types", types))
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, form: to_form(changeset, as: :endpoint), selected: types)}
  end

  def handle_event("save", %{"endpoint" => params}, socket) when is_map(params) do
    types = checked_types(params)
    attrs = Map.put(params, "event_types", types)

    case Webhooks.create_endpoint(socket.assigns.current_scope, attrs) do
      {:ok, endpoint} ->
        {:noreply,
         socket
         |> assign(:new_endpoint, endpoint)
         |> push_patch(to: socket.assigns.base_path)}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign(socket, form: to_form(changeset, as: :endpoint), selected: types)}

      {:error, reason} ->
        {:noreply,
         socket
         |> put_flash(:error, error_message(reason))
         |> push_patch(to: socket.assigns.base_path)}
    end
  end

  def handle_event("dismiss_secret", _params, socket) do
    {:noreply, assign(socket, :new_endpoint, nil)}
  end

  # Forged or malformed events end here.
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <div id="webhooks-page" class="space-y-6">
      <.header icon="hero-bolt">
        Webhooks
        <:subtitle>
          Endpoints that receive this account's events as signed HTTPS requests.
        </:subtitle>
        <:actions>
          <.button
            :if={@can_manage? and not @impersonating?}
            id="new-webhook-endpoint"
            patch={"#{@base_path}/new"}
            variant="primary"
            size="sm"
            icon="hero-plus-mini"
          >
            Add endpoint
          </.button>
        </:actions>
      </.header>

      <.table
        id="webhook-endpoints"
        rows={@endpoints}
        row_id={&"webhook-endpoints-#{&1.id}"}
        empty={@endpoints == []}
      >
        <:empty_state>
          <.empty_state id="webhook-endpoints-empty" icon="hero-bolt" title="No endpoints yet">
            Add an endpoint to send this account's events to another system.
            <:actions :if={@can_manage? and not @impersonating?}>
              <.button patch={"#{@base_path}/new"} variant="primary" size="sm">
                Add endpoint
              </.button>
            </:actions>
          </.empty_state>
        </:empty_state>
        <:col :let={endpoint} label="URL">
          <.link
            navigate={"#{@base_path}/#{endpoint.id}"}
            class="ui-link block max-w-xs truncate font-mono text-xs"
            title={endpoint.url}
          >
            {endpoint.url}
          </.link>
          <span :if={endpoint.description} class="block text-xs text-muted">
            {endpoint.description}
          </span>
        </:col>
        <:col :let={endpoint} label="Events">
          <span class="flex flex-wrap gap-1">
            <.tag :for={type <- endpoint.event_types}>{type}</.tag>
          </span>
        </:col>
        <:col :let={endpoint} label="Status">
          <.endpoint_status id={"webhook-endpoint-status-#{endpoint.id}"} endpoint={endpoint} />
        </:col>
        <:col :let={endpoint} label="Added">
          <span class="font-mono text-xs">{Format.timestamp(endpoint.inserted_at)}</span>
        </:col>
      </.table>
    </div>

    <.editor_dialog
      :if={@live_action == :new}
      id="webhook-endpoint-modal"
      title="Add endpoint"
      on_cancel={JS.patch(@base_path)}
    >
      <.endpoint_form
        form={@form}
        id="webhook-endpoint-form"
        selected={@selected}
        cancel={@base_path}
        submit_label="Add endpoint"
      />
    </.editor_dialog>

    <.editor_dialog
      :if={@new_endpoint}
      id="webhook-secret-modal"
      title="Signing secret"
      on_cancel="dismiss_secret"
    >
      <.notice kind="warning" class="mb-4">
        Copy it now and keep it with the receiver. You can reveal it again from the endpoint's page.
      </.notice>
      <div class="flex items-start gap-2">
        <div class="min-w-0 flex-1">
          <.input
            id="webhook-new-secret"
            name="webhook_secret"
            value={@new_endpoint.secret}
            readonly
            aria-label="Signing secret"
            class="ui-input font-mono"
          />
        </div>
        <.copy_button
          id="copy-webhook-new-secret"
          value={@new_endpoint.secret}
          label="Copy the secret"
          class="mt-2"
        />
      </div>
      <.dialog_actions>
        <.button
          id="dismiss-webhook-secret"
          variant="primary"
          navigate={"#{@base_path}/#{@new_endpoint.id}"}
        >
          Done
        </.button>
      </.dialog_actions>
    </.editor_dialog>
    """
  end
end

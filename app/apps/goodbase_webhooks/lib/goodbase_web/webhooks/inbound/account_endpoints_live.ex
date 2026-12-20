defmodule GoodBaseWeb.Webhooks.Inbound.AccountEndpointsLive do
  @moduledoc """
  Account dashboard page for account-scoped inbound webhook endpoints
  (`/dashboard/accounts/:account_slug/webhooks/inbound`).

  Needs `inbound_webhooks:view`; adding an endpoint needs
  `inbound_webhooks:manage` and is refused while impersonating.
  """
  use GoodBaseWeb, :live_view

  import GoodBaseWeb.Webhooks.Components,
    only: [binding_options: 2, grant_picker: 1]

  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization
  alias GoodBase.Webhooks.Inbound
  alias GoodBase.Webhooks.Inbound.Endpoint
  alias GoodBaseWeb.Format
  alias Phoenix.HTML.Form

  on_mount {GoodBaseWeb.UserAuth, {:require_permission, "inbound_webhooks:view"}}

  @auth_type_options [
    {"Standard Webhooks", "standard_webhooks"},
    {"HMAC-SHA256 header", "hmac_sha256"},
    {"Bearer token", "bearer"},
    {"Custom header secret", "header_secret"}
  ]

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope
    {:ok, handlers} = Inbound.list_account_handlers(scope)
    base_path = ~p"/dashboard/accounts/#{socket.assigns.current_account.slug}/webhooks/inbound"

    {:ok,
     assign(socket,
       active_nav: :inbound_webhooks,
       base_path: base_path,
       can_manage?: Authorization.can?(scope, "inbound_webhooks:manage"),
       impersonating?: Scope.impersonating?(scope),
       handlers: handlers,
       new_endpoint: nil,
       secret_mode: "generate",
       secret_value: "",
       selected_handler: List.first(handlers),
       binding: nil,
       binding_error: nil,
       auth_type_options: @auth_type_options
     )}
  end

  @doc "Refreshes management controls when the member's roles change live."
  @spec permissions_changed(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def permissions_changed(socket) do
    scope = socket.assigns.current_scope
    can_manage? = Authorization.can?(scope, "inbound_webhooks:manage")
    socket = assign(socket, can_manage?: can_manage?)

    if can_manage? do
      if socket.assigns.live_action == :new and socket.assigns.selected_handler do
        assign(socket, binding: binding_options(scope, socket.assigns.selected_handler))
      else
        socket
      end
    else
      socket = assign(socket, new_endpoint: nil)

      if socket.assigns.live_action == :new do
        push_patch(socket, to: socket.assigns.base_path)
      else
        socket
      end
    end
  end

  @impl true
  def handle_params(_params, _url, socket) do
    scope = socket.assigns.current_scope
    {:ok, endpoints} = Inbound.list_account_endpoints(scope)
    {:ok, handlers} = Inbound.list_account_handlers(scope)

    socket =
      assign(socket,
        endpoints: endpoints,
        availability: Inbound.availability_by_id(endpoints),
        handlers: handlers
      )

    case socket.assigns.live_action do
      :index ->
        {:noreply,
         assign(socket,
           page_title: "Inbound webhooks",
           breadcrumbs: [%{label: "Inbound webhooks"}],
           binding_error: nil
         )}

      :new ->
        if socket.assigns.can_manage? and not socket.assigns.impersonating? do
          default_handler = List.first(handlers)
          defaults = default_form_attrs(default_handler)

          {:noreply,
           assign(socket,
             page_title: "Add inbound endpoint",
             breadcrumbs: [
               %{label: "Inbound webhooks", to: socket.assigns.base_path},
               %{label: "Add endpoint"}
             ],
             selected_handler: default_handler,
             binding: binding_options(scope, default_handler),
             binding_error: nil,
             secret_mode: "generate",
             secret_value: "",
             auth_config: %{},
             form:
               to_form(
                 Inbound.change_endpoint(
                   %Endpoint{account_id: socket.assigns.current_account.id},
                   defaults
                 ),
                 as: :endpoint
               )
           )}
        else
          {:noreply,
           socket
           |> put_flash(:error, error_message(:unauthorized))
           |> push_patch(to: socket.assigns.base_path)}
        end
    end
  end

  @impl true
  def handle_event("validate", %{"endpoint" => params}, socket) when is_map(params) do
    handler = find_handler(socket.assigns.handlers, params["handler"])
    secret_mode = Map.get(params, "secret_mode", socket.assigns.secret_mode)
    secret_value = Map.get(params, "secret", "")
    auth_config = build_auth_config(params)
    attrs = Map.put(params, "auth_config", auth_config)

    changeset =
      %Endpoint{account_id: socket.assigns.current_account.id}
      |> Inbound.change_endpoint(attrs)
      |> maybe_validate_pasted_secret(secret_mode, secret_value)
      |> Map.put(:action, :validate)

    {:noreply,
     socket
     |> assign_handler(handler)
     |> assign(
       binding_error: nil,
       secret_mode: secret_mode,
       secret_value: secret_value,
       auth_config: auth_config,
       form: to_form(changeset, as: :endpoint)
     )}
  end

  def handle_event("save", %{"endpoint" => params}, socket) when is_map(params) do
    handler = find_handler(socket.assigns.handlers, params["handler"])
    secret_mode = Map.get(params, "secret_mode", "generate")
    secret_value = Map.get(params, "secret", "")
    auth_config = build_auth_config(params)

    attrs =
      params
      |> Map.take(["name", "description", "handler", "auth_type", "service_account_id"])
      |> Map.put("auth_config", auth_config)
      |> maybe_put_secret(secret_mode, secret_value)

    case Inbound.create_account_endpoint(socket.assigns.current_scope, attrs) do
      {:ok, endpoint} ->
        {:noreply,
         socket
         |> assign(:new_endpoint, endpoint)
         |> push_patch(to: socket.assigns.base_path)}

      {:error, %Ecto.Changeset{} = changeset} ->
        changeset =
          if Map.has_key?(params, "service_account_id") do
            %{
              changeset
              | params:
                  Map.put(
                    changeset.params || %{},
                    "service_account_id",
                    params["service_account_id"]
                  )
            }
          else
            changeset
          end

        {:noreply,
         socket
         |> assign_handler(handler)
         |> assign(
           binding_error: nil,
           secret_mode: secret_mode,
           secret_value: secret_value,
           auth_config: auth_config,
           form: to_form(changeset, as: :endpoint)
         )}

      # The picked identity or the member's rights changed since the form
      # loaded: offer the current choices instead of closing the form.
      {:error, reason} when reason in [:invalid_service_account, :unauthorized] and handler.action ->
        changeset =
          %Endpoint{account_id: socket.assigns.current_account.id}
          |> Inbound.change_endpoint(Map.delete(attrs, "service_account_id"))

        {:noreply,
         assign(socket,
           selected_handler: handler,
           binding: binding_options(socket.assigns.current_scope, handler),
           binding_error: stale_message(reason),
           secret_mode: secret_mode,
           secret_value: secret_value,
           auth_config: auth_config,
           form: to_form(changeset, as: :endpoint)
         )}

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

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp default_form_attrs(nil), do: %{}

  defp default_form_attrs(%{key: key, verifier_mode: :configurable}),
    do: %{"handler" => key, "auth_type" => "standard_webhooks"}

  defp default_form_attrs(%{key: key}), do: %{"handler" => key}

  defp find_handler(handlers, key), do: Enum.find(handlers, &(&1.key == key))

  # Loads the service accounts again only when the handler changes.
  defp assign_handler(socket, handler) do
    if socket.assigns.selected_handler == handler and socket.assigns.binding do
      socket
    else
      assign(socket,
        selected_handler: handler,
        binding: binding_options(socket.assigns.current_scope, handler)
      )
    end
  end

  defp stale_message(:invalid_service_account),
    do: "That service account is no longer active or available. Pick another."

  defp stale_message(:unauthorized),
    do: "That service account can no longer run this action, or you can no longer delegate it."

  defp can_bind?(nil), do: true
  defp can_bind?(%{missing: missing, services: services}), do: missing == [] and services != []

  defp build_auth_config(params) do
    %{
      "header" => params["auth_header"],
      "prefix" => params["auth_prefix"],
      "encoding" => params["auth_encoding"],
      "timestamp_header" => params["auth_timestamp_header"],
      "timestamp_tolerance_seconds" => params["auth_timestamp_tolerance_seconds"]
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)
    |> Map.new()
  end

  defp maybe_put_secret(attrs, "paste", secret), do: Map.put(attrs, "secret", secret)
  defp maybe_put_secret(attrs, _generate, _secret), do: attrs

  defp maybe_validate_pasted_secret(changeset, "paste", secret) do
    auth_type = Ecto.Changeset.get_field(changeset, :auth_type)

    case Endpoint.validate_secret(auth_type, secret) do
      :ok -> changeset
      {:error, msg} -> Ecto.Changeset.add_error(changeset, :secret, msg)
    end
  end

  defp maybe_validate_pasted_secret(changeset, _mode, _secret), do: changeset

  defp current_auth_type(form) do
    case Form.input_value(form, :auth_type) do
      atom when is_atom(atom) and not is_nil(atom) -> Atom.to_string(atom)
      str when is_binary(str) -> str
      _ -> "standard_webhooks"
    end
  end

  defp auth_label(:standard_webhooks), do: "Standard Webhooks"
  defp auth_label(:hmac_sha256), do: "HMAC-SHA256"
  defp auth_label(:bearer), do: "Bearer"
  defp auth_label(:header_secret), do: "Header secret"
  defp auth_label(:custom), do: "Custom"
  defp auth_label(_), do: "—"

  defp error_message(:unauthorized), do: "You do not have permission to do that."

  @impl true
  def render(assigns) do
    ~H"""
    <div id="account-inbound-webhooks-page" class="space-y-6">
      <.header icon="hero-arrow-down-tray">
        Inbound webhooks
        <:subtitle>
          Account webhook receivers backed by verified integrations. Each endpoint gets an
          unguessable URL and encrypted signing secret.
        </:subtitle>
        <:actions>
          <.button
            :if={@can_manage? and @handlers != [] and not @impersonating?}
            id="new-account-inbound-endpoint"
            patch={"#{@base_path}/new"}
            variant="primary"
            size="sm"
            icon="hero-plus-mini"
          >
            Add endpoint
          </.button>
        </:actions>
      </.header>

      <.notice :if={@handlers == []} id="account-inbound-no-handlers" kind="info">
        No inbound webhook integrations are enabled for accounts yet.
      </.notice>

      <.table
        id="account-inbound-endpoints"
        rows={@endpoints}
        row_id={&"account-inbound-endpoints-#{&1.id}"}
        empty={@endpoints == []}
      >
        <:empty_state>
          <.empty_state
            id="account-inbound-endpoints-empty"
            icon="hero-arrow-down-tray"
            title="No inbound endpoints yet"
          >
            Create an endpoint to generate a receiver URL and signing secret for an external service.
            <:actions :if={@can_manage? and @handlers != [] and not @impersonating?}>
              <.button patch={"#{@base_path}/new"} variant="primary" size="sm">
                Add endpoint
              </.button>
            </:actions>
          </.empty_state>
        </:empty_state>
        <:col :let={endpoint} label="Name">
          <.link
            navigate={"#{@base_path}/#{endpoint.id}"}
            class="ui-link font-medium"
          >
            {endpoint.name}
          </.link>
          <span :if={endpoint.description} class="block text-xs text-muted">
            {endpoint.description}
          </span>
        </:col>
        <:col :let={endpoint} label="Handler">
          <span class="flex items-center gap-1.5">
            <.tag>{endpoint.handler}</.tag>
            <.tag :if={endpoint.plugin_id}>{endpoint.plugin_id} / {endpoint.plugin_activation}</.tag>
            <.status_badge
              :if={@availability[endpoint.id] != :ok}
              id={"account-inbound-handler-unavailable-#{endpoint.id}"}
              kind="error"
            >
              Unavailable
            </.status_badge>
          </span>
        </:col>
        <:col :let={endpoint} label="Receiver URL">
          <span class="flex items-center gap-1.5">
            <span
              class="block max-w-xs truncate font-mono text-xs text-muted"
              title={Inbound.endpoint_url(endpoint)}
            >
              {Inbound.endpoint_url(endpoint)}
            </span>
            <.copy_button
              id={"copy-account-inbound-url-#{endpoint.id}"}
              value={Inbound.endpoint_url(endpoint)}
              label={"Copy URL for #{endpoint.name}"}
            />
          </span>
        </:col>
        <:col :let={endpoint} label="Verification">
          <span class="font-mono text-xs">{auth_label(endpoint.auth_type)}</span>
        </:col>
        <:col :let={endpoint} label="Status">
          <.status_badge
            id={"account-inbound-endpoint-status-#{endpoint.id}"}
            kind={if endpoint.enabled, do: "primary", else: "error"}
            dot
          >
            {if endpoint.enabled, do: "On", else: "Off"}
          </.status_badge>
        </:col>
        <:col :let={endpoint} label="Last received">
          <span class="font-mono text-xs">{Format.timestamp(endpoint.last_received_at)}</span>
        </:col>
      </.table>
    </div>

    <.editor_dialog
      :if={@live_action == :new}
      id="account-inbound-endpoint-modal"
      title="Add inbound endpoint"
      on_cancel={JS.patch(@base_path)}
    >
      <.form for={@form} id="account-inbound-endpoint-form" phx-change="validate" phx-submit="save">
        <.input
          field={@form[:handler]}
          type="select"
          label="Handler"
          options={Enum.map(@handlers, &{"#{&1.name} (#{&1.key})", &1.key})}
          required
        />
        <p :if={@selected_handler && @selected_handler.description != ""} class="mb-3 text-xs text-muted">
          {@selected_handler.description}
        </p>
        <p
          :if={@selected_handler && @selected_handler.verifier_mode == :pinned}
          class="mb-3 text-xs text-muted"
        >
          Verification: <.tag>{auth_label(@selected_handler.auth_type)}</.tag>
        </p>

        <.grant_picker
          :if={@binding}
          id="account-inbound-grant-picker"
          binding={@binding}
          field={@form[:service_account_id]}
          error={@binding_error}
        />

        <.input field={@form[:name]} label="Name" placeholder="Production webhook" required />
        <.input field={@form[:description]} label="Description" placeholder="Optional note" />

        <div
          :if={@selected_handler && @selected_handler.verifier_mode == :configurable}
          id="account-inbound-auth-fields"
          class="space-y-3 border-t border-base-300 pt-3 mt-3"
        >
          <.input
            field={@form[:auth_type]}
            type="select"
            label="Verification method"
            options={@auth_type_options}
          />
          <.input
            :if={current_auth_type(@form) in ["hmac_sha256", "header_secret"]}
            id="account-inbound-auth-header"
            name="endpoint[auth_header]"
            label="Signature header"
            placeholder="x-signature-256"
            value={@auth_config["header"] || ""}
          />
          <.input
            :if={current_auth_type(@form) == "hmac_sha256"}
            id="account-inbound-auth-prefix"
            name="endpoint[auth_prefix]"
            label="Header prefix"
            placeholder="sha256="
            value={@auth_config["prefix"] || ""}
          />
          <.input
            :if={current_auth_type(@form) == "hmac_sha256"}
            id="account-inbound-auth-encoding"
            type="select"
            name="endpoint[auth_encoding]"
            label="Digest encoding"
            options={[{"Hex", "hex"}, {"Base64", "base64"}]}
            value={@auth_config["encoding"] || "hex"}
          />
          <.input
            :if={current_auth_type(@form) == "hmac_sha256"}
            id="account-inbound-auth-ts-header"
            name="endpoint[auth_timestamp_header]"
            label="Timestamp header (optional)"
            placeholder="x-webhook-timestamp"
            value={@auth_config["timestamp_header"] || ""}
          />
          <p
            :for={err <- Enum.map(@form[:auth_config].errors, &translate_error/1)}
            class="text-xs text-error"
          >
            {err}
          </p>
        </div>

        <div class="mt-4 space-y-3 border-t border-base-300 pt-3">
          <.choice_group
            id="account-inbound-secret-mode"
            type="radio"
            legend="Signing secret"
            name="endpoint[secret_mode]"
            selected={@secret_mode}
            options={[
              %{
                id: "account-secret-mode-generate",
                value: "generate",
                label: "Generate a secret",
                description: "Create a random secret you copy into the sender."
              },
              %{
                id: "account-secret-mode-paste",
                value: "paste",
                label: "Paste an existing secret",
                description: "Use a secret the external provider already issued."
              }
            ]}
          />
          <.input
            :if={@secret_mode == "paste"}
            id="account-inbound-pasted-secret"
            name="endpoint[secret]"
            label="Provider secret"
            value={@secret_value}
            errors={Enum.map(@form[:secret].errors, &translate_error/1)}
            autocomplete="off"
          />
        </div>

        <.dialog_actions>
          <.button patch={@base_path} variant="ghost">Cancel</.button>
          <.button
            variant="primary"
            disabled={not can_bind?(@binding)}
            phx-disable-with="Saving..."
          >
            Add endpoint
          </.button>
        </.dialog_actions>
      </.form>
    </.editor_dialog>

    <.editor_dialog
      :if={@new_endpoint}
      id="account-inbound-secret-modal"
      title="Endpoint ready"
      on_cancel="dismiss_secret"
    >
      <.notice kind="warning" class="mb-4">
        Copy the receiver URL and signing secret now. You can reveal or rotate the secret later from
        the endpoint's page.
      </.notice>
      <div class="space-y-3">
        <div class="flex items-start gap-2">
          <div class="min-w-0 flex-1">
            <.input
              id="account-inbound-new-url"
              name="inbound_url"
              label="Receiver URL"
              value={Inbound.endpoint_url(@new_endpoint)}
              readonly
            />
          </div>
          <.copy_button
            id="copy-account-inbound-new-url"
            value={Inbound.endpoint_url(@new_endpoint)}
            label="Copy receiver URL"
            class="mt-7"
          />
        </div>
        <div class="flex items-start gap-2">
          <div class="min-w-0 flex-1">
            <.input
              id="account-inbound-new-secret"
              name="inbound_secret"
              label="Signing secret"
              value={@new_endpoint.secret}
              readonly
            />
          </div>
          <.copy_button
            id="copy-account-inbound-new-secret"
            value={@new_endpoint.secret}
            label="Copy signing secret"
            class="mt-7"
          />
        </div>
      </div>
      <.dialog_actions>
        <.button
          id="dismiss-account-inbound-secret"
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

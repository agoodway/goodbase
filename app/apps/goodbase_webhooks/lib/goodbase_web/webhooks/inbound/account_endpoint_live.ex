defmodule GoodBaseWeb.Webhooks.Inbound.AccountEndpointLive do
  @moduledoc """
  Account dashboard detail page for one account-scoped inbound webhook endpoint
  (`/dashboard/accounts/:account_slug/webhooks/inbound/:id`): receiver URL,
  verification config, secret reveal/rotate, `LiveFilter` received-events log,
  payload/header/attempt inspection sheet, and manual replay.

  Needs `inbound_webhooks:view`; mutations, secret operations, and replay need
  `inbound_webhooks:manage` and are re-checked in `GoodBase.Webhooks.Inbound`.
  """
  use GoodBaseWeb, :live_view

  import GoodBaseWeb.Webhooks.Components, only: [format_second: 1, format_time: 1]

  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization
  alias GoodBase.Webhooks.Inbound
  alias GoodBase.Webhooks.Inbound.{Catalog, Handler}
  alias Phoenix.HTML.Form

  on_mount {GoodBaseWeb.UserAuth, {:require_permission, "inbound_webhooks:view"}}

  @page_size 50
  @statuses ~w(pending processed ignored failed)
  @auth_type_options [
    {"Standard Webhooks", "standard_webhooks"},
    {"HMAC-SHA256 header", "hmac_sha256"},
    {"Bearer token", "bearer"},
    {"Custom header secret", "header_secret"}
  ]

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope
    base_path = ~p"/dashboard/accounts/#{socket.assigns.current_account.slug}/webhooks/inbound"

    {:ok,
     socket
     |> assign(
       active_nav: :inbound_webhooks,
       base_path: base_path,
       can_manage?: Authorization.can?(scope, "inbound_webhooks:manage"),
       impersonating?: Scope.impersonating?(scope),
       confirm: nil,
       rotating?: false,
       rotate_mode: "generate",
       rotate_secret_value: "",
       rotate_overlap_hours: "24",
       rotate_error: nil,
       secret: nil,
       auth_type_options: @auth_type_options
     )
     |> stream_configure(:events, dom_id: &"account-inbound-event-#{&1.id}")}
  end

  @doc "Refreshes management controls when the member's roles change live."
  @spec permissions_changed(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def permissions_changed(socket) do
    can_manage? = Authorization.can?(socket.assigns.current_scope, "inbound_webhooks:manage")
    socket = assign(socket, can_manage?: can_manage?)

    if can_manage? do
      socket
    else
      socket = assign(socket, confirm: nil, rotating?: false, secret: nil, rotate_error: nil)

      if socket.assigns.live_action == :edit and is_binary(socket.assigns[:endpoint_path]) do
        push_patch(socket, to: socket.assigns.endpoint_path)
      else
        socket
      end
    end
  end

  @impl true
  def handle_params(params, _url, socket) do
    case Inbound.get_account_endpoint(socket.assigns.current_scope, params["id"]) do
      {:ok, endpoint} ->
        query = Map.drop(string_params(params), ["id", "event_id", "account_slug"])
        path = "#{socket.assigns.base_path}/#{endpoint.id}"

        {:noreply,
         socket
         |> assign(
           endpoint: endpoint,
           endpoint_path: path,
           query: query,
           page_title: endpoint.name,
           breadcrumbs: [
             %{label: "Inbound webhooks", to: socket.assigns.base_path},
             %{label: endpoint.name}
           ],
           handler_eligible?: Catalog.eligible?(endpoint.handler, :account),
           configurable?: configurable_handler?(endpoint.handler)
         )
         |> apply_filters(query)
         |> apply_action(socket.assigns.live_action, params)}

      {:error, reason} ->
        {:noreply,
         socket
         |> put_flash(:error, error_message(reason))
         |> push_navigate(to: socket.assigns.base_path)}
    end
  end

  defp apply_action(socket, :edit, _params) do
    if socket.assigns.can_manage? do
      endpoint = socket.assigns.endpoint

      assign(socket,
        form: to_form(Inbound.change_endpoint(endpoint, %{}), as: :endpoint),
        auth_config: endpoint.auth_config || %{},
        event: nil
      )
    else
      socket
      |> assign(event: nil)
      |> put_flash(:error, error_message(:unauthorized))
      |> push_patch(to: socket.assigns.endpoint_path)
    end
  end

  defp apply_action(socket, :event, %{"event_id" => id}) do
    with {:ok, event} <- Inbound.get_account_event(socket.assigns.current_scope, id),
         true <- event.endpoint_id == socket.assigns.endpoint.id do
      assign(socket, event: event)
    else
      _ ->
        socket
        |> assign(event: nil)
        |> put_flash(:error, error_message(:not_found))
        |> push_patch(to: list_path(socket))
    end
  end

  defp apply_action(socket, _action, _params), do: assign(socket, event: nil)

  defp list_path(socket), do: with_query(socket.assigns.endpoint_path, socket.assigns.query)
  defp with_query(path, query) when query == %{}, do: path
  defp with_query(path, query), do: path <> "?" <> URI.encode_query(query)

  @impl true
  def handle_info({:livefilter, :updated, params}, socket) do
    {:noreply, push_patch(socket, to: with_query(socket.assigns.endpoint_path, params))}
  end

  ## Events

  @impl true
  def handle_event("validate", %{"endpoint" => params}, socket) when is_map(params) do
    {attrs, auth_config} = edit_attrs(socket, params)

    changeset =
      socket.assigns.endpoint
      |> Inbound.change_endpoint(attrs)
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, auth_config: auth_config, form: to_form(changeset, as: :endpoint))}
  end

  def handle_event("save", %{"endpoint" => params}, socket) when is_map(params) do
    {attrs, auth_config} = edit_attrs(socket, params)

    case Inbound.update_account_endpoint(
           socket.assigns.current_scope,
           socket.assigns.endpoint.id,
           attrs
         ) do
      {:ok, _endpoint} ->
        {:noreply,
         socket
         |> put_flash(:info, "Endpoint saved.")
         |> push_patch(to: socket.assigns.endpoint_path)}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         assign(socket, auth_config: auth_config, form: to_form(changeset, as: :endpoint))}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, error_message(reason))}
    end
  end

  def handle_event("enable", _params, socket),
    do: toggle(socket, &Inbound.enable_account_endpoint/2, "Endpoint turned on.")

  def handle_event("disable", _params, socket),
    do: toggle(socket, &Inbound.disable_account_endpoint/2, "Endpoint turned off.")

  def handle_event("ask_delete", _params, socket) do
    if socket.assigns.can_manage? do
      {:noreply, assign(socket, confirm: :delete)}
    else
      {:noreply, put_flash(socket, :error, error_message(:unauthorized))}
    end
  end

  def handle_event("open_rotate", _params, socket) do
    if socket.assigns.can_manage? and not socket.assigns.impersonating? do
      {:noreply,
       assign(socket,
         rotating?: true,
         rotate_mode: "generate",
         rotate_secret_value: "",
         rotate_overlap_hours: "24",
         rotate_error: nil
       )}
    else
      {:noreply, put_flash(socket, :error, error_message(:unauthorized))}
    end
  end

  def handle_event("validate_rotate", %{"rotate" => params}, socket) when is_map(params) do
    {:noreply,
     assign(socket,
       rotate_mode: Map.get(params, "mode", "generate"),
       rotate_secret_value: Map.get(params, "secret", ""),
       rotate_overlap_hours: Map.get(params, "overlap_hours", "24"),
       rotate_error: nil
     )}
  end

  def handle_event("rotate", %{"rotate" => params}, socket) when is_map(params) do
    scope = socket.assigns.current_scope
    id = socket.assigns.endpoint.id
    mode = Map.get(params, "mode", "generate")

    attrs =
      %{"overlap_hours" => Map.get(params, "overlap_hours", "24")}
      |> maybe_put_rotate_secret(mode, Map.get(params, "secret", ""))

    with {:ok, _endpoint} <- Inbound.rotate_account_secret(scope, id, attrs),
         {:ok, secrets} <- Inbound.reveal_account_secret(scope, id) do
      {:noreply, assign(socket, rotating?: false, rotate_error: nil, secret: secrets)}
    else
      {:error, %Ecto.Changeset{} = changeset} ->
        msg =
          changeset.errors
          |> Enum.map_join(", ", fn {field, err} -> "#{field}: #{translate_error(err)}" end)

        {:noreply, assign(socket, rotate_error: msg)}

      {:error, reason} ->
        {:noreply, socket |> assign(rotating?: false) |> put_flash(:error, error_message(reason))}
    end
  end

  def handle_event("reveal", _params, socket) do
    case Inbound.reveal_account_secret(socket.assigns.current_scope, socket.assigns.endpoint.id) do
      {:ok, secrets} -> {:noreply, assign(socket, secret: secrets)}
      {:error, reason} -> {:noreply, put_flash(socket, :error, error_message(reason))}
    end
  end

  def handle_event("delete", _params, socket) do
    case Inbound.delete_account_endpoint(socket.assigns.current_scope, socket.assigns.endpoint.id) do
      {:ok, _} ->
        {:noreply,
         socket
         |> put_flash(:info, "Endpoint deleted.")
         |> push_navigate(to: socket.assigns.base_path)}

      {:error, reason} ->
        {:noreply, socket |> assign(confirm: nil) |> put_flash(:error, error_message(reason))}
    end
  end

  def handle_event("replay", %{"id" => id}, socket) when is_binary(id) do
    case Inbound.replay_account_event(socket.assigns.current_scope, id) do
      {:ok, _event} -> {:noreply, put_flash(socket, :info, "Replay queued.")}
      {:error, reason} -> {:noreply, put_flash(socket, :error, error_message(reason))}
    end
  end

  def handle_event("load-more", _params, socket) do
    {:noreply, load_page(socket, socket.assigns.cursor)}
  end

  def handle_event("cancel_dialog", _params, socket) do
    {:noreply, assign(socket, confirm: nil, rotating?: false, secret: nil, rotate_error: nil)}
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp toggle(socket, fun, msg) do
    case fun.(socket.assigns.current_scope, socket.assigns.endpoint.id) do
      {:ok, endpoint} ->
        {:noreply, socket |> assign(endpoint: endpoint) |> put_flash(:info, msg)}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, error_message(reason))}
    end
  end

  defp maybe_put_rotate_secret(attrs, "paste", secret), do: Map.put(attrs, "secret", secret)
  defp maybe_put_rotate_secret(attrs, _generate, _secret), do: attrs

  ## Events log & LiveFilter

  defp apply_filters(socket, query) do
    config = filter_config()
    {parsed, _other} = LiveFilter.from_params(query, config)
    filters = offered_filters(parsed)

    socket
    |> LiveFilter.init(config, filters)
    |> assign(list_options: list_options(filters))
    |> load_page(nil)
  end

  defp load_page(socket, cursor) do
    opts =
      [endpoint_id: socket.assigns.endpoint.id, limit: @page_size] ++
        socket.assigns.list_options ++ if(cursor, do: [after: cursor], else: [])

    {:ok, %{events: events, next_after: next}} =
      Inbound.list_account_events(socket.assigns.current_scope, opts)

    socket
    |> assign(cursor: next, empty?: if(cursor, do: false, else: events == []))
    |> stream(:events, events, reset: is_nil(cursor))
  end

  defp filter_config do
    [
      LiveFilter.select(:status,
        label: "Status",
        operators: [:eq],
        options: @statuses,
        always_on: true
      ),
      LiveFilter.text(:event_type,
        label: "Event type",
        operators: [:eq, :ilike],
        default_operator: :eq,
        mode: :command
      ),
      LiveFilter.datetime(:since,
        label: "Since (UTC)",
        operators: [:gte],
        default_operator: :gte,
        time_format: :twenty_four_hour
      )
    ]
  end

  defp string_params(params), do: Map.filter(params, fn {_k, v} -> is_binary(v) end)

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
    for filter <- filters, {:ok, opt} <- [list_option(filter)], do: opt
  end

  defp list_option(%{field: :status, operator: :eq, value: status}) when status in @statuses,
    do: {:ok, {:status, String.to_existing_atom(status)}}

  defp list_option(%{field: :event_type, operator: :eq, value: val})
       when is_binary(val) and val != "",
       do: {:ok, {:event_type, val}}

  defp list_option(%{field: :event_type, operator: :ilike, value: val})
       when is_binary(val) and val != "",
       do: {:ok, {:event_type_ilike, String.replace(val, "*", "%")}}

  defp list_option(%{field: :since, operator: :gte, value: value}) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, time, 0} ->
        {:ok, {:since, time}}

      _ ->
        case NaiveDateTime.from_iso8601(value) do
          {:ok, naive} -> {:ok, {:since, DateTime.from_naive!(naive, "Etc/UTC")}}
          {:error, _} -> :error
        end
    end
  end

  defp list_option(_filter), do: :error

  ## Formatting helpers

  defp configurable_handler?(key) do
    with {:ok, mod} <- Catalog.fetch_for_scope(key, :account),
         {:ok, :configurable} <- Handler.normalize_verifier(mod.verifier()) do
      true
    else
      _ -> false
    end
  end

  defp edit_attrs(socket, params) do
    if socket.assigns.configurable? and not socket.assigns.impersonating? do
      auth_config = build_auth_config(params)

      attrs =
        params
        |> Map.take(["name", "description", "auth_type"])
        |> Map.put("auth_config", auth_config)

      {attrs, auth_config}
    else
      {Map.take(params, ["name", "description"]), socket.assigns.auth_config}
    end
  end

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

  defp status_kind(:processed), do: "primary"
  defp status_kind(:failed), do: "error"
  defp status_kind(_), do: "neutral"

  defp pretty(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> Jason.encode!(decoded, pretty: true)
      {:error, _} -> body
    end
  end

  defp pretty_map(map), do: Jason.encode!(map || %{}, pretty: true)

  defp error_message(:unauthorized), do: "You do not have permission to do that."
  defp error_message(:not_found), do: "That inbound webhook endpoint or event no longer exists."

  defp error_message(:handler_ineligible),
    do: "This handler is no longer eligible for account endpoints."

  defp error_message(_), do: "Something went wrong. Try again."

  @impl true
  def render(assigns) do
    ~H"""
    <div id="account-inbound-endpoint-page" class="space-y-6">
      <.header icon="hero-arrow-down-tray">
        {@endpoint.name}
        <:subtitle>{@endpoint.description || "Inbound webhook endpoint"}</:subtitle>
        <:actions :if={@can_manage?}>
          <.button
            id="account-inbound-edit"
            patch={"#{@endpoint_path}/edit"}
            variant="soft"
            size="sm"
            icon="hero-pencil-square-mini"
          >
            Edit
          </.button>
          <.button
            :if={@endpoint.enabled}
            id="account-inbound-disable"
            type="button"
            variant="ghost"
            size="sm"
            phx-click="disable"
          >
            Turn off
          </.button>
          <.button
            :if={not @endpoint.enabled}
            id="account-inbound-enable"
            type="button"
            variant="primary"
            size="sm"
            phx-click="enable"
          >
            Turn on
          </.button>
          <.button
            id="account-inbound-delete"
            type="button"
            variant="ghost"
            size="sm"
            icon="hero-trash-mini"
            phx-click="ask_delete"
          >
            Delete
          </.button>
        </:actions>
      </.header>

      <.notice :if={not @handler_eligible?} id="account-inbound-ineligible-handler-notice" kind="error">
        Handler <.tag>{@endpoint.handler}</.tag> is not enabled for account endpoints. Incoming
        requests are rejected with 404 and queued processing or replay is disabled. You can still
        inspect past events or delete this endpoint.
      </.notice>

      <.notice :if={not @endpoint.enabled} id="account-inbound-disabled-notice" kind="warning">
        This endpoint is off. Incoming requests are rejected with 404 until it is turned on.
      </.notice>

      <.panel title="Endpoint" icon="hero-cog-6-tooth">
        <.list>
          <:item title="Receiver URL">
            <span class="flex items-center justify-end gap-2">
              <span class="break-all font-mono text-xs">{Inbound.endpoint_url(@endpoint)}</span>
              <.copy_button
                id="copy-account-inbound-endpoint-url"
                value={Inbound.endpoint_url(@endpoint)}
                label="Copy receiver URL"
              />
            </span>
          </:item>
          <:item title="Status">
            <.status_badge
              id="account-inbound-endpoint-status"
              kind={if @endpoint.enabled, do: "primary", else: "error"}
              dot
            >
              {if @endpoint.enabled, do: "On", else: "Off"}
            </.status_badge>
          </:item>
          <:item title="Handler">
            <.tag>{@endpoint.handler}</.tag>
          </:item>
          <:item title="Verification">
            <span class="font-mono text-xs">{auth_label(@endpoint.auth_type)}</span>
          </:item>
          <:item :if={@endpoint.description} title="Description">
            <span>{@endpoint.description}</span>
          </:item>
          <:item title="Last received">
            <span class="font-mono text-xs">{format_time(@endpoint.last_received_at)}</span>
          </:item>
          <:item title="Signing secret">
            <span :if={@impersonating?} class="text-muted">Hidden while impersonating</span>
            <span :if={not @impersonating? and not @can_manage?} class="text-muted">Hidden</span>
            <span :if={@can_manage? and not @impersonating?} class="flex justify-end gap-2">
              <.button
                id="account-inbound-reveal"
                type="button"
                variant="ghost"
                size="sm"
                phx-click="reveal"
              >
                Reveal
              </.button>
              <.button
                id="account-inbound-rotate"
                type="button"
                variant="ghost"
                size="sm"
                phx-click="open_rotate"
              >
                Rotate
              </.button>
            </span>
          </:item>
        </.list>
      </.panel>

      <section id="account-inbound-events-section" class="space-y-3">
        <.header>
          Received events
          <:subtitle>Verified events accepted by this endpoint, newest first. Times are UTC.</:subtitle>
        </.header>

        <div id="account-inbound-event-filters" class="flex flex-wrap items-center gap-2">
          <LiveFilter.bar filter={@livefilter} theme={:neutral} variant={:neutral} />
        </div>

        <.table id="account-inbound-events" rows={@streams.events}>
          <:col :let={{_id, event}} label="Received (UTC)">
            <.link
              id={"open-account-inbound-event-#{event.id}"}
              patch={with_query("#{@endpoint_path}/events/#{event.id}", @query)}
              class="ui-link whitespace-nowrap font-mono text-xs tabular-nums"
            >
              {format_second(event.received_at)}
            </.link>
          </:col>
          <:col :let={{_id, event}} label="Event type">
            <.tag :if={event.event_type}>{event.event_type}</.tag>
            <span :if={is_nil(event.event_type)} class="text-xs text-muted">—</span>
          </:col>
          <:col :let={{_id, event}} label="External ID">
            <span class="font-mono text-xs text-muted">{event.external_id || "—"}</span>
          </:col>
          <:col :let={{_id, event}} label="Status">
            <.status_badge
              id={"account-inbound-event-status-#{event.id}"}
              kind={status_kind(event.status)}
            >
              {event.status |> Atom.to_string() |> String.capitalize()}
            </.status_badge>
          </:col>
          <:col :let={{_id, event}} label="Attempts">
            <span class="font-mono text-xs">{event.attempt_count}</span>
          </:col>
        </.table>

        <.empty_state
          :if={@empty?}
          id="account-inbound-events-empty"
          icon="hero-inbox"
          title="No events"
        >
          {if @query == %{},
            do: "No verified webhooks have arrived at this URL yet.",
            else: "Change or clear the filters to see more events."}
        </.empty_state>

        <.load_more :if={@cursor} id="account-inbound-load-more" phx-click="load-more" />
      </section>
    </div>

    <.editor_dialog
      :if={@live_action == :edit}
      id="account-inbound-edit-modal"
      title="Edit inbound endpoint"
      on_cancel={JS.patch(@endpoint_path)}
    >
      <.form for={@form} id="account-inbound-edit-form" phx-change="validate" phx-submit="save">
        <.input field={@form[:name]} label="Name" required />
        <.input field={@form[:description]} label="Description" />

        <div
          :if={@configurable? and not @impersonating?}
          id="account-inbound-edit-auth-fields"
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
            name="endpoint[auth_header]"
            label="Signature header"
            value={@auth_config["header"] || ""}
          />
          <.input
            :if={current_auth_type(@form) == "hmac_sha256"}
            name="endpoint[auth_prefix]"
            label="Header prefix"
            value={@auth_config["prefix"] || ""}
          />
          <.input
            :if={current_auth_type(@form) == "hmac_sha256"}
            type="select"
            name="endpoint[auth_encoding]"
            label="Digest encoding"
            options={[{"Hex", "hex"}, {"Base64", "base64"}]}
            value={@auth_config["encoding"] || "hex"}
          />
          <.input
            :if={current_auth_type(@form) == "hmac_sha256"}
            name="endpoint[auth_timestamp_header]"
            label="Timestamp header (optional)"
            value={@auth_config["timestamp_header"] || ""}
          />
        </div>

        <.dialog_actions>
          <.button patch={@endpoint_path} variant="ghost">Cancel</.button>
          <.button variant="primary" phx-disable-with="Saving...">Save endpoint</.button>
        </.dialog_actions>
      </.form>
    </.editor_dialog>

    <.editor_dialog
      :if={@rotating?}
      id="account-inbound-rotate-modal"
      title="Rotate signing secret"
      on_cancel="cancel_dialog"
    >
      <.form
        for={%{}}
        as={:rotate}
        id="account-inbound-rotate-form"
        phx-change="validate_rotate"
        phx-submit="rotate"
      >
        <.notice :if={@rotate_error} kind="error" class="mb-3">{@rotate_error}</.notice>
        <.choice_group
          id="account-inbound-rotate-mode"
          type="radio"
          legend="New secret"
          name="rotate[mode]"
          selected={@rotate_mode}
          options={[
            %{
              id: "account-rotate-mode-generate",
              value: "generate",
              label: "Generate a new secret",
              description: "Create a random secret for this endpoint."
            },
            %{
              id: "account-rotate-mode-paste",
              value: "paste",
              label: "Paste a provider secret",
              description: "Use a rotated secret issued by the external service."
            }
          ]}
        />
        <.input
          :if={@rotate_mode == "paste"}
          id="account-inbound-rotate-secret-input"
          name="rotate[secret]"
          label="New provider secret"
          value={@rotate_secret_value}
          autocomplete="off"
        />
        <.input
          id="account-inbound-rotate-overlap"
          name="rotate[overlap_hours]"
          type="number"
          label="Overlap window (hours)"
          value={@rotate_overlap_hours}
          min="0"
          max="168"
        />
        <p class="mt-1 text-xs text-muted">
          The current secret remains valid alongside the new one for this many hours. Set to 0 to
          invalidate immediately.
        </p>
        <.dialog_actions>
          <.button type="button" variant="ghost" phx-click="cancel_dialog">Cancel</.button>
          <.button variant="primary" phx-disable-with="Rotating...">Rotate secret</.button>
        </.dialog_actions>
      </.form>
    </.editor_dialog>

    <.editor_dialog
      :if={@secret}
      id="account-inbound-secret-modal"
      title="Signing secret"
      on_cancel="cancel_dialog"
    >
      <div class="flex items-start gap-2">
        <div class="min-w-0 flex-1">
          <.input
            id="account-inbound-secret"
            name="inbound_secret"
            label="Current secret"
            value={@secret.secret}
            readonly
          />
        </div>
        <.copy_button
          id="copy-account-inbound-secret"
          value={@secret.secret}
          label="Copy signing secret"
          class="mt-7"
        />
      </div>
      <p
        :if={@secret.previous_secret}
        id="account-inbound-previous-secret"
        class="mt-3 text-sm text-muted"
      >
        The previous secret also verifies until
        <span class="font-mono">{format_time(@secret.previous_secret_expires_at)}</span>.
      </p>
      <.dialog_actions>
        <.button id="dismiss-account-inbound-secret" variant="primary" phx-click="cancel_dialog">
          Done
        </.button>
      </.dialog_actions>
    </.editor_dialog>

    <.confirm_dialog
      :if={@confirm == :delete}
      id="account-inbound-delete-dialog"
      title="Delete inbound endpoint"
      confirm_label="Delete endpoint"
      on_confirm="delete"
      on_cancel="cancel_dialog"
    >
      Delete <strong>{@endpoint.name}</strong> and all of its received events and attempt history?
      Incoming requests to its URL will immediately receive 404.
    </.confirm_dialog>

    <.sheet
      :if={@live_action == :event and @event}
      id="account-inbound-event-sheet"
      title="Received event"
      on_cancel={JS.patch(with_query(@endpoint_path, @query))}
    >
      <:description>
        <.tag :if={@event.event_type}>{@event.event_type}</.tag>
        <span class="font-mono">{@event.id}</span>
      </:description>
      <div class="space-y-4">
        <.list>
          <:item title="Status">
            <.status_badge
              id="account-inbound-event-detail-status"
              kind={status_kind(@event.status)}
            >
              {@event.status |> Atom.to_string() |> String.capitalize()}
            </.status_badge>
          </:item>
          <:item :if={@event.external_id} title="External ID">
            <span class="font-mono text-xs">{@event.external_id}</span>
          </:item>
          <:item title="Received">
            <span class="font-mono text-xs">{format_second(@event.received_at)}</span>
          </:item>
          <:item :if={@event.processed_at} title="Processed">
            <span class="font-mono text-xs">{format_second(@event.processed_at)}</span>
          </:item>
          <:item title="Attempts">{@event.attempt_count}</:item>
          <:item :if={@event.last_error} title="Last error">
            <span class="font-mono text-xs text-error break-all">{@event.last_error}</span>
          </:item>
        </.list>

        <.table
          id="account-inbound-event-attempts"
          rows={@event.attempts}
          empty={@event.attempts == []}
        >
          <:empty_state>
            <.empty_state
              id="account-inbound-attempts-empty"
              icon="hero-clock"
              title="No attempts yet"
            >
              Waiting for the worker to pick up this event.
            </.empty_state>
          </:empty_state>
          <:col :let={attempt} label="Time (UTC)">
            <span class="whitespace-nowrap font-mono text-xs">
              {format_second(attempt.attempted_at)}
            </span>
            <.status_badge :if={attempt.manual}>Manual</.status_badge>
          </:col>
          <:col :let={attempt} label="Outcome">
            <.status_badge kind={status_kind(attempt.outcome)}>
              {attempt.outcome |> Atom.to_string() |> String.capitalize()}
            </.status_badge>
          </:col>
          <:col :let={attempt} label="Duration">
            <span class="font-mono text-xs">{attempt.duration_ms} ms</span>
          </:col>
          <:col :let={attempt} label="Error">
            <span
              class="block max-w-[14rem] truncate font-mono text-xs text-muted"
              title={attempt.error}
            >
              {attempt.error || "—"}
            </span>
          </:col>
        </.table>

        <.code_block id="account-inbound-event-payload" title="Payload">
          <:source>{pretty(@event.raw_body)}</:source>
        </.code_block>

        <.code_block id="account-inbound-event-headers" title="Headers (sanitized)">
          <:source>{pretty_map(@event.headers)}</:source>
        </.code_block>
      </div>
      <:footer>
        <.button
          type="button"
          variant="ghost"
          phx-click={JS.patch(with_query(@endpoint_path, @query))}
        >
          Close
        </.button>
        <.button
          :if={@can_manage? and @handler_eligible?}
          id="replay-account-inbound-event"
          type="button"
          variant="primary"
          phx-click="replay"
          phx-value-id={@event.id}
          phx-disable-with="Queuing..."
        >
          Replay
        </.button>
      </:footer>
    </.sheet>
    """
  end
end

defmodule GoodBaseWeb.Webhooks.EndpointLive do
  @moduledoc """
  One webhook endpoint: its settings, its secret, test sends, and its
  deliveries log. Needs `webhooks:view`; every action needs
  `webhooks:manage`, which `GoodBase.Webhooks` re-checks on each one.

  The log's filters are a LiveFilter bar kept in the URL query string
  (`status=eq.failed`, `type=eq.<name>`, `since=gte.<time>`), so a filtered
  log can be shared. `/deliveries/:delivery_id` opens one delivery beside
  the log, with its payload and every attempt.
  """
  use GoodBaseWeb, :live_view

  import GoodBaseWeb.Webhooks.Components

  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization
  alias GoodBase.Webhooks
  alias GoodBase.Webhooks.Catalog

  on_mount {GoodBaseWeb.UserAuth, {:require_permission, "webhooks:view"}}

  @page_size 50
  @statuses ~w(pending succeeded failed)

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope

    {:ok,
     socket
     |> assign(
       active_nav: :webhooks,
       can_manage?: Authorization.can?(scope, "webhooks:manage"),
       impersonating?: Scope.impersonating?(scope),
       base_path: ~p"/dashboard/accounts/#{socket.assigns.current_account.slug}/webhooks",
       confirm: nil,
       secret: nil,
       testing?: false
     )
     |> stream_configure(:deliveries, dom_id: &"delivery-#{&1.id}")}
  end

  @impl true
  def handle_params(params, _url, socket) do
    case Webhooks.get_endpoint(socket.assigns.current_scope, params["id"]) do
      {:ok, endpoint} ->
        query = Map.drop(string_params(params), ["id", "delivery_id", "account_slug"])
        path = "#{socket.assigns.base_path}/#{endpoint.id}"

        {:noreply,
         socket
         |> assign(
           endpoint: endpoint,
           endpoint_path: path,
           query: query,
           page_title: endpoint.url,
           breadcrumbs: [
             %{label: "Webhooks", to: socket.assigns.base_path},
             %{label: URI.parse(endpoint.url).host || "Endpoint"}
           ]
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
    endpoint = socket.assigns.endpoint

    assign(socket,
      form: to_form(Webhooks.change_endpoint(endpoint, %{}), as: :endpoint),
      selected: endpoint.event_types,
      delivery: nil
    )
  end

  defp apply_action(socket, :delivery, %{"delivery_id" => id}) do
    with {:ok, delivery} <- Webhooks.get_delivery(socket.assigns.current_scope, id),
         true <- delivery.endpoint_id == socket.assigns.endpoint.id do
      assign(socket, delivery: delivery)
    else
      _ ->
        socket
        |> assign(delivery: nil)
        |> put_flash(:error, error_message(:not_found))
        |> push_patch(to: list_path(socket))
    end
  end

  defp apply_action(socket, _action, _params), do: assign(socket, delivery: nil)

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
    types = checked_types(params)

    changeset =
      socket.assigns.endpoint
      |> Webhooks.change_endpoint(Map.put(params, "event_types", types))
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, form: to_form(changeset, as: :endpoint), selected: types)}
  end

  def handle_event("save", %{"endpoint" => params}, socket) when is_map(params) do
    types = checked_types(params)
    attrs = params |> Map.take(["url", "description"]) |> Map.put("event_types", types)

    case Webhooks.update_endpoint(socket.assigns.current_scope, socket.assigns.endpoint.id, attrs) do
      {:ok, _endpoint} ->
        {:noreply,
         socket
         |> put_flash(:info, "Endpoint saved.")
         |> push_patch(to: socket.assigns.endpoint_path)}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign(socket, form: to_form(changeset, as: :endpoint), selected: types)}

      {:error, reason} ->
        {:noreply, failed(socket, reason)}
    end
  end

  def handle_event("enable", _params, socket),
    do:
      endpoint_action(
        socket,
        &Webhooks.enable_endpoint/2,
        "Endpoint on. Pending deliveries are being sent."
      )

  def handle_event("disable", _params, socket),
    do:
      endpoint_action(
        socket,
        &Webhooks.disable_endpoint/2,
        "Endpoint off. New events wait until it is on."
      )

  def handle_event("ask", %{"what" => what}, socket) when what in ["delete", "rotate"] do
    {:noreply, assign(socket, confirm: String.to_existing_atom(what))}
  end

  def handle_event("cancel_dialog", _params, socket) do
    {:noreply, assign(socket, confirm: nil, secret: nil, testing?: false)}
  end

  def handle_event("delete", _params, socket) do
    case Webhooks.delete_endpoint(socket.assigns.current_scope, socket.assigns.endpoint.id) do
      {:ok, _} ->
        {:noreply,
         socket
         |> put_flash(:info, "Endpoint deleted.")
         |> push_navigate(to: socket.assigns.base_path)}

      {:error, reason} ->
        {:noreply, socket |> assign(confirm: nil) |> failed(reason)}
    end
  end

  def handle_event("reveal", _params, socket) do
    case Webhooks.reveal_secret(socket.assigns.current_scope, socket.assigns.endpoint.id) do
      {:ok, secrets} -> {:noreply, assign(socket, secret: secrets)}
      {:error, reason} -> {:noreply, failed(socket, reason)}
    end
  end

  def handle_event("rotate", _params, socket) do
    scope = socket.assigns.current_scope
    id = socket.assigns.endpoint.id

    with {:ok, _endpoint} <- Webhooks.rotate_secret(scope, id),
         {:ok, secrets} <- Webhooks.reveal_secret(scope, id) do
      {:noreply, assign(socket, confirm: nil, secret: secrets)}
    else
      {:error, reason} -> {:noreply, socket |> assign(confirm: nil) |> failed(reason)}
    end
  end

  def handle_event("open_test", _params, socket) do
    {:noreply, assign(socket, testing?: true)}
  end

  def handle_event("send_test", %{"test" => %{"type" => type}}, socket) when is_binary(type) do
    case Webhooks.send_test(socket.assigns.current_scope, socket.assigns.endpoint.id, type) do
      {:ok, _delivery} ->
        {:noreply,
         socket
         |> assign(testing?: false)
         |> put_flash(:info, "Test event queued.")
         |> load_page(nil)}

      {:error, reason} ->
        {:noreply, socket |> assign(testing?: false) |> failed(reason)}
    end
  end

  def handle_event("redeliver", %{"id" => id}, socket) when is_binary(id) do
    case Webhooks.redeliver(socket.assigns.current_scope, id) do
      {:ok, _delivery} -> {:noreply, put_flash(socket, :info, "Redelivery queued.")}
      {:error, reason} -> {:noreply, failed(socket, reason)}
    end
  end

  def handle_event("load-more", _params, socket) do
    {:noreply, load_page(socket, socket.assigns.cursor)}
  end

  # Forged or malformed events end here.
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp endpoint_action(socket, fun, message) do
    case fun.(socket.assigns.current_scope, socket.assigns.endpoint.id) do
      {:ok, endpoint} ->
        {:noreply, socket |> assign(endpoint: endpoint) |> put_flash(:info, message)}

      {:error, reason} ->
        {:noreply, failed(socket, reason)}
    end
  end

  defp failed(socket, reason), do: put_flash(socket, :error, error_message(reason))

  ## Deliveries log

  defp apply_filters(socket, query) do
    config = filter_config(query)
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

    {:ok, deliveries} = Webhooks.list_deliveries(socket.assigns.current_scope, opts)

    next =
      if length(deliveries) == @page_size, do: List.last(deliveries).id

    socket
    |> assign(cursor: next, empty?: if(cursor, do: false, else: deliveries == []))
    |> stream(:deliveries, deliveries, reset: is_nil(cursor))
  end

  defp filter_config(query) do
    [
      LiveFilter.select(:status,
        label: "Status",
        operators: [:eq],
        options: @statuses,
        always_on: true
      ),
      LiveFilter.select(:type,
        label: "Event",
        operators: [:eq],
        options: type_options(query["type"]),
        always_on: true
      ),
      LiveFilter.datetime(:since,
        label: "Since (UTC)",
        operators: [:gte],
        default_operator: :gte,
        time_format: :twenty_four_hour
      )
    ]
  end

  # The catalog's types, plus the one filtered by when it left the catalog.
  defp type_options("eq." <> type) when type != "" do
    names = Catalog.names() |> MapSet.to_list() |> Enum.sort()

    if String.valid?(type) and not String.contains?(type, <<0>>) and type not in names,
      do: Enum.sort([type | names]),
      else: names
  end

  defp type_options(_param), do: Catalog.names() |> MapSet.to_list() |> Enum.sort()

  # LiveFilter reads string values only; `?status[]=a` is not a filter.
  defp string_params(params), do: Map.filter(params, fn {_key, value} -> is_binary(value) end)

  # Keeps the filters whose operator the bar offers.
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

  defp list_option(%{field: :status, operator: :eq, value: status}) when status in @statuses,
    do: {:ok, {:status, String.to_existing_atom(status)}}

  defp list_option(%{field: :type, operator: :eq, value: type})
       when is_binary(type) and type != "" do
    if String.contains?(type, <<0>>), do: :error, else: {:ok, {:event_type, type}}
  end

  defp list_option(%{field: :since, operator: :gte, value: value}) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, time, 0} ->
        {:ok, {:since, time}}

      {:ok, _time, _offset} ->
        :error

      {:error, _} ->
        case NaiveDateTime.from_iso8601(value) do
          {:ok, naive} -> {:ok, {:since, DateTime.from_naive!(naive, "Etc/UTC")}}
          {:error, _} -> :error
        end
    end
  end

  defp list_option(_filter), do: :error

  defp pretty(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> Jason.encode!(decoded, pretty: true)
      {:error, _} -> body
    end
  end

  defp attempt_result(%{status_code: nil, error: error}), do: error || "No response"
  defp attempt_result(%{status_code: code}), do: "HTTP #{code}"

  ## Rendering

  @impl true
  def render(assigns) do
    assigns = assign(assigns, test_types: type_options(nil))

    ~H"""
    <div id="webhook-endpoint-page" class="space-y-6">
      <.header icon="hero-bolt">
        <span class="break-all font-mono text-base">{@endpoint.url}</span>
        <:subtitle>{@endpoint.description || "Webhook endpoint"}</:subtitle>
        <:actions :if={@can_manage?}>
          <.button
            id="webhook-edit"
            patch={"#{@endpoint_path}/edit"}
            variant="soft"
            size="sm"
            icon="hero-pencil-square-mini"
          >
            Edit
          </.button>
          <.button
            :if={@endpoint.enabled}
            id="webhook-send-test"
            type="button"
            variant="soft"
            size="sm"
            icon="hero-paper-airplane-mini"
            phx-click="open_test"
          >
            Send test event
          </.button>
          <.button
            :if={@endpoint.enabled}
            id="webhook-disable"
            type="button"
            variant="ghost"
            size="sm"
            phx-click="disable"
          >
            Turn off
          </.button>
          <.button
            :if={not @endpoint.enabled}
            id="webhook-enable"
            type="button"
            variant="primary"
            size="sm"
            phx-click="enable"
          >
            Turn on
          </.button>
          <.button
            id="webhook-delete"
            type="button"
            variant="ghost"
            size="sm"
            icon="hero-trash-mini"
            phx-click="ask"
            phx-value-what="delete"
          >
            Delete
          </.button>
        </:actions>
      </.header>

      <.notice :if={not @endpoint.enabled} id="webhook-disabled-notice" kind="warning">
        {disabled_text(@endpoint)}
      </.notice>

      <.panel title="Endpoint" icon="hero-cog-6-tooth">
        <.list>
          <:item title="Status">
            <.endpoint_status id="webhook-endpoint-status" endpoint={@endpoint} />
          </:item>
          <:item title="Events">
            <span class="flex flex-wrap justify-end gap-1">
              <.tag :for={type <- @endpoint.event_types}>{type}</.tag>
            </span>
          </:item>
          <:item :if={@endpoint.failing_since} title="Failing since">
            <span class="font-mono text-xs">{format_time(@endpoint.failing_since)}</span>
          </:item>
          <:item title="Added">
            <span class="font-mono text-xs">{format_time(@endpoint.inserted_at)}</span>
          </:item>
          <:item title="Signing secret">
            <span :if={not @can_manage? or @impersonating?} class="text-muted">Hidden</span>
            <span :if={@can_manage? and not @impersonating?} class="flex justify-end gap-2">
              <.button id="webhook-reveal" type="button" variant="ghost" size="sm" phx-click="reveal">
                Reveal
              </.button>
              <.button
                id="webhook-rotate"
                type="button"
                variant="ghost"
                size="sm"
                phx-click="ask"
                phx-value-what="rotate"
              >
                Rotate
              </.button>
            </span>
          </:item>
        </.list>
      </.panel>

      <section id="webhook-deliveries-section" class="space-y-3">
        <.header>
          Deliveries
          <:subtitle>Each event sent to this endpoint, newest first. Times are UTC.</:subtitle>
        </.header>

        <div id="webhook-delivery-filters" class="flex flex-wrap items-center gap-2">
          <LiveFilter.bar filter={@livefilter} theme={:neutral} variant={:neutral} />
        </div>

        <.table id="webhook-deliveries" rows={@streams.deliveries}>
          <:col :let={{_id, delivery}} label="Time (UTC)">
            <.link
              id={"open-delivery-#{delivery.id}"}
              patch={with_query("#{@endpoint_path}/deliveries/#{delivery.id}", @query)}
              class="ui-link whitespace-nowrap font-mono text-xs tabular-nums"
            >
              {format_second(delivery.inserted_at)}
            </.link>
          </:col>
          <:col :let={{_id, delivery}} label="Event">
            <span class="flex flex-wrap items-center gap-1">
              <.tag>{delivery.event.type}</.tag>
              <.status_badge :if={delivery.event.test}>Test</.status_badge>
            </span>
          </:col>
          <:col :let={{_id, delivery}} label="Status">
            <.delivery_status id={"delivery-status-#{delivery.id}"} delivery={delivery} />
          </:col>
          <:col :let={{_id, delivery}} label="Attempts">
            <span class="font-mono text-xs">{delivery.attempt_count}</span>
          </:col>
          <:col :let={{_id, delivery}} label="Last response">
            <span class="font-mono text-xs">
              {if delivery.last_status_code, do: "HTTP #{delivery.last_status_code}", else: "—"}
            </span>
          </:col>
        </.table>

        <.empty_state
          :if={@empty?}
          id="webhook-deliveries-empty"
          icon="hero-inbox"
          title="No deliveries"
        >
          {if @query == %{},
            do: "Nothing has been sent here yet. Send a test event to see one.",
            else: "Change or clear the filters to see more deliveries."}
        </.empty_state>

        <.load_more :if={@cursor} id="load-more" phx-click="load-more" />
      </section>
    </div>

    <.editor_dialog
      :if={@live_action == :edit}
      id="webhook-endpoint-modal"
      title="Edit endpoint"
      on_cancel={JS.patch(@endpoint_path)}
    >
      <.endpoint_form
        form={@form}
        id="webhook-endpoint-form"
        selected={@selected}
        cancel={@endpoint_path}
        submit_label="Save endpoint"
      />
    </.editor_dialog>

    <.editor_dialog :if={@testing?} id="webhook-test-modal" title="Send test event" on_cancel="cancel_dialog">
      <.form for={%{}} as={:test} id="webhook-test-form" phx-submit="send_test">
        <p class="mb-4 text-sm text-muted">
          Sends the type's example data to this endpoint, whatever it subscribes to.
        </p>
        <.input
          type="select"
          id="webhook-test-type"
          name="test[type]"
          label="Event type"
          options={@test_types}
          value={List.first(@test_types)}
        />
        <.dialog_actions>
          <.button type="button" variant="ghost" phx-click="cancel_dialog">Cancel</.button>
          <.button variant="primary" phx-disable-with="Sending...">Send test event</.button>
        </.dialog_actions>
      </.form>
    </.editor_dialog>

    <.confirm_dialog
      :if={@confirm == :delete}
      id="webhook-delete-dialog"
      title="Delete endpoint"
      confirm_label="Delete endpoint"
      on_confirm="delete"
      on_cancel="cancel_dialog"
    >
      Events stop going to <strong class="break-all">{@endpoint.url}</strong>
      and its delivery log is deleted. This cannot be undone.
    </.confirm_dialog>

    <.confirm_dialog
      :if={@confirm == :rotate}
      id="webhook-rotate-dialog"
      title="Rotate secret"
      confirm_label="Rotate secret"
      on_confirm="rotate"
      on_cancel="cancel_dialog"
      destructive={false}
    >
      A new secret signs every request from now on. The current one keeps signing beside it for 24 hours, so the receiver can switch over.
    </.confirm_dialog>

    <.editor_dialog :if={@secret} id="webhook-secret-modal" title="Signing secret" on_cancel="cancel_dialog">
      <div class="flex items-start gap-2">
        <div class="min-w-0 flex-1">
          <.input
            id="webhook-secret"
            name="webhook_secret"
            label="Current secret"
            value={@secret.secret}
            readonly
          />
        </div>
        <.copy_button id="copy-webhook-secret" value={@secret.secret} label="Copy the secret" class="mt-7" />
      </div>
      <p :if={@secret.previous_secret} id="webhook-previous-secret" class="mt-3 text-sm text-muted">
        The previous secret also signs until
        <span class="font-mono">{format_time(@secret.previous_secret_expires_at)}</span>.
      </p>
      <.dialog_actions>
        <.button id="dismiss-webhook-secret" variant="primary" phx-click="cancel_dialog">
          Done
        </.button>
      </.dialog_actions>
    </.editor_dialog>

    <.sheet
      :if={@live_action == :delivery and @delivery}
      id="webhook-delivery-sheet"
      title="Delivery"
      on_cancel={JS.patch(with_query(@endpoint_path, @query))}
    >
      <:description>
        <.tag>{@delivery.event.type}</.tag> · event <span class="font-mono">{@delivery.event_id}</span>
      </:description>
      <div class="space-y-4">
        <.list>
          <:item title="Status">
            <.delivery_status id="delivery-detail-status" delivery={@delivery} />
          </:item>
          <:item title="Attempts">{@delivery.attempt_count}</:item>
          <:item :if={@delivery.status == :pending and @delivery.next_attempt_at} title="Next attempt">
            <span class="font-mono text-xs">{format_second(@delivery.next_attempt_at)}</span>
          </:item>
          <:item :if={@delivery.delivered_at} title="Delivered">
            <span class="font-mono text-xs">{format_second(@delivery.delivered_at)}</span>
          </:item>
        </.list>

        <.table id="delivery-attempts" rows={@delivery.attempts} empty={@delivery.attempts == []}>
          <:empty_state>
            <.empty_state id="delivery-attempts-empty" icon="hero-clock" title="No attempts yet">
              The first attempt is on its way.
            </.empty_state>
          </:empty_state>
          <:col :let={attempt} label="Time (UTC)">
            <span class="whitespace-nowrap font-mono text-xs">{format_second(attempt.attempted_at)}</span>
            <.status_badge :if={attempt.manual}>Manual</.status_badge>
          </:col>
          <:col :let={attempt} label="Result">
            <span class="font-mono text-xs">{attempt_result(attempt)}</span>
          </:col>
          <:col :let={attempt} label="Time taken">
            <span class="font-mono text-xs">{attempt.duration_ms} ms</span>
          </:col>
          <:col :let={attempt} label="Response (from the receiver)">
            <span class="block max-w-[14rem] truncate font-mono text-xs text-muted" title={attempt.response_body}>
              {attempt.response_body || "—"}
            </span>
          </:col>
        </.table>

        <.code_block id="delivery-payload" title="Payload">
          <:source>{pretty(@delivery.event.body)}</:source>
        </.code_block>
      </div>
      <:footer>
        <.button type="button" variant="ghost" phx-click={JS.patch(with_query(@endpoint_path, @query))}>
          Close
        </.button>
        <.button
          :if={@can_manage? and @endpoint.enabled}
          id="redeliver-delivery"
          type="button"
          variant="primary"
          phx-click="redeliver"
          phx-value-id={@delivery.id}
          phx-disable-with="Queuing..."
        >
          Redeliver
        </.button>
      </:footer>
    </.sheet>
    """
  end

  defp disabled_text(%{disabled_reason: :gone}),
    do:
      "This endpoint answered 410 Gone, so it was turned off. Turn it on to send its pending deliveries."

  defp disabled_text(%{disabled_reason: :failing}),
    do:
      "Every delivery to this endpoint failed for 5 days, so it was turned off. Fix the receiver, then turn it on to send its pending deliveries."

  defp disabled_text(_endpoint),
    do: "This endpoint is off. New events wait until it is on."
end

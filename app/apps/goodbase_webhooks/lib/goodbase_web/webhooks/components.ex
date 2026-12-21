defmodule GoodBaseWeb.Webhooks.Components do
  @moduledoc """
  UI specific to webhooks, built only from the shared pattern components:
  the endpoint form with its event type picker, the endpoint and delivery
  status badges, and the service account picker for inbound actions.
  """
  use GoodBaseWeb, :html

  alias GoodBase.Authorization
  alias GoodBase.Webhooks.{Catalog, Delivery, Endpoint, Inbound}

  @doc """
  The endpoint form: URL, description and one choice group per event
  source, each offering the whole source (`"<key>:*"`) and its types.
  """
  attr :form, Phoenix.HTML.Form, required: true
  attr :id, :string, required: true
  attr :selected, :list, required: true
  attr :cancel, :string, required: true
  attr :submit_label, :string, required: true

  def endpoint_form(assigns) do
    assigns =
      assign(assigns,
        groups: Catalog.grouped(),
        type_errors: Enum.map(assigns.form[:event_types].errors, &translate_error/1)
      )

    ~H"""
    <.form for={@form} id={@id} phx-change="validate" phx-submit="save">
      <.input
        field={@form[:url]}
        type="url"
        label="URL"
        placeholder="https://example.com/webhooks"
        required
      />
      <.input field={@form[:description]} type="text" label="Description" />
      <.notice :if={@groups == []} kind="warning">
        No event types are declared. List a source under the webhooks config to add some.
      </.notice>
      <.choice_group
        :for={{{source, types}, index} <- Enum.with_index(@groups)}
        id={"#{@id}-types-#{source.key()}"}
        legend={source.name()}
        name="endpoint[event_types][]"
        options={type_options(@id, source, types)}
        selected={@selected}
        allow_empty={index == 0}
        errors={if index == 0, do: @type_errors, else: []}
      />
      <fieldset id={"#{@id}-auth"} class="space-y-2">
        <legend class="ui-field-label">Auth header (optional)</legend>
        <p class="text-sm text-muted">
          Sent with every delivery, for a receiver that checks a fixed credential instead of
          the signature.
        </p>
        <.input
          field={@form[:auth_header]}
          type="text"
          label="Header name"
          placeholder="Authorization"
          autocomplete="off"
          hint="Leave empty to send no extra header."
        />
        <.input
          field={@form[:auth_value]}
          value={@form.params["auth_value"] || ""}
          type="password"
          label="Value"
          placeholder={if Endpoint.auth?(@form.data), do: "Saved, hidden", else: "Bearer <token>"}
          autocomplete="new-password"
          hint={
            if Endpoint.auth?(@form.data),
              do: "Leave empty to keep the saved value. It is never shown again.",
              else: "Never shown again after you save."
          }
        />
      </fieldset>
      <.dialog_actions>
        <.button patch={@cancel} variant="ghost">Cancel</.button>
        <.button variant="primary" phx-disable-with="Saving...">{@submit_label}</.button>
      </.dialog_actions>
    </.form>
    """
  end

  defp type_options(form_id, source, types) do
    [
      %{
        id: "#{form_id}-type-#{source.key()}-all",
        value: "#{source.key()}:*",
        label: "Every #{source.name()} event",
        description: "Includes types added later."
      }
      | for type <- types do
          %{
            id: "#{form_id}-type-#{String.replace(type.name, ":", "-")}",
            value: type.name,
            label: type.label,
            description: type.description
          }
        end
    ]
  end

  @doc "The checked event types from form params, without the blank `allow_empty` sends."
  @spec checked_types(map()) :: [String.t()]
  def checked_types(params) do
    params
    |> Map.get("event_types", [])
    |> List.wrap()
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
  end

  @doc "An endpoint's status in words: on, failing, or off and why."
  attr :endpoint, Endpoint, required: true
  attr :id, :string, default: nil

  def endpoint_status(assigns) do
    ~H"""
    <.status_badge id={@id} kind={endpoint_kind(@endpoint)} dot>
      {endpoint_label(@endpoint)}
    </.status_badge>
    """
  end

  defp endpoint_kind(%Endpoint{enabled: false}), do: "error"
  defp endpoint_kind(%Endpoint{failing_since: %DateTime{}}), do: "error"
  defp endpoint_kind(_endpoint), do: "primary"

  defp endpoint_label(%Endpoint{enabled: false, disabled_reason: :gone}), do: "Off: gone"
  defp endpoint_label(%Endpoint{enabled: false, disabled_reason: :failing}), do: "Off: failing"
  defp endpoint_label(%Endpoint{enabled: false}), do: "Off"
  defp endpoint_label(%Endpoint{failing_since: %DateTime{}}), do: "Failing"
  defp endpoint_label(_endpoint), do: "On"

  @doc "A delivery's status in words."
  attr :delivery, Delivery, required: true
  attr :id, :string, default: nil

  def delivery_status(assigns) do
    ~H"""
    <.status_badge id={@id} kind={delivery_kind(@delivery.status)}>
      {@delivery.status |> Atom.to_string() |> String.capitalize()}
    </.status_badge>
    """
  end

  defp delivery_kind(:succeeded), do: "primary"
  defp delivery_kind(:failed), do: "error"
  defp delivery_kind(:pending), do: "neutral"

  @doc """
  What `scope` may bind an account inbound action to: the permissions the
  action needs, the ones the member lacks to delegate them, and the service
  accounts able to run it. Nil for handlers that are not account actions.
  """
  @spec binding_options(GoodBase.Accounts.Scope.t(), map() | nil) :: map() | nil
  def binding_options(scope, %{action: true, key: key, permissions: permissions}) do
    missing =
      Enum.reject(
        ["service_accounts:view", "service_accounts:delegate" | permissions],
        &Authorization.can?(scope, &1)
      )

    services =
      with [] <- missing,
           {:ok, services} <- Inbound.list_account_grant_candidates(scope, key) do
        services
      else
        _ -> []
      end

    %{permissions: permissions, missing: missing, services: services}
  end

  def binding_options(_scope, _handler), do: nil

  @doc """
  The service account picker for an account inbound action, or the reason
  the member cannot pick one.
  """
  attr :id, :string, required: true
  attr :binding, :map, required: true
  attr :field, Phoenix.HTML.FormField, required: true
  attr :error, :string, default: nil, doc: "why the last pick was refused"

  def grant_picker(assigns) do
    ~H"""
    <div id={@id} class="space-y-3">
      <p class="text-xs text-muted">
        This action runs as a service account and can use only these permissions:
        <.tag :for={permission <- @binding.permissions}>{permission}</.tag>
      </p>
      <.notice :if={@error} id={"#{@id}-stale"} kind="error">{@error}</.notice>
      <.notice :if={@binding.missing != []} id={"#{@id}-denied"} kind="warning">
        You cannot let a service account run this action. You need
        <.tag :for={permission <- @binding.missing}>{permission}</.tag>
      </.notice>
      <.notice
        :if={@binding.missing == [] and @binding.services == []}
        id={"#{@id}-empty"}
        kind="info"
      >
        No active service account holds every permission above. Give one to a service account,
        then come back to pick it.
      </.notice>
      <.input
        :if={@binding.missing == [] and @binding.services != []}
        field={@field}
        type="select"
        label="Runs as"
        prompt="Pick a service account"
        options={Enum.map(@binding.services, &{&1.name, &1.id})}
        required
      />
    </div>
    """
  end

  @doc "A time to the second, for delivery attempts."
  @spec format_second(DateTime.t() | nil) :: String.t()
  def format_second(nil), do: "—"
  def format_second(%DateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M:%S UTC")

  @doc "The flash message for a refused or failed webhooks action."
  @spec error_message(term()) :: String.t()
  def error_message(:unauthorized), do: "You do not have permission to do that."
  def error_message(:not_found), do: "That webhook endpoint or delivery no longer exists."
  def error_message(:endpoint_disabled), do: "Enable the endpoint first."
  def error_message(:unknown_event_type), do: "Pick an event type from the list."
  def error_message(:payload_too_large), do: "The event is too large to send."
  def error_message(_other), do: "Something went wrong. Try again."
end

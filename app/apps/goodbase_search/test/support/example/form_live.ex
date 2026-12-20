defmodule GoodBase.SearchExample.FormLive do
  @moduledoc false
  use GoodBaseWeb, :live_view

  import GoodBase.SearchWeb.Components

  alias GoodBase.SearchExample.{Cities, Customers}

  @impl true
  def mount(params, _session, socket) do
    initial = %{
      "customer_id" => params["customer_id"],
      "member_ids" => split(params["member_ids"]),
      "country_id" => params["country_id"],
      "city_id" => params["city_id"],
      "city_ids" => split(params["city_ids"])
    }

    {:ok,
     assign(socket,
       page_title: "Search example",
       initial: initial,
       form: to_form(initial, as: :place),
       changes: 0,
       saved: nil
     )}
  end

  defp split(nil), do: []
  defp split(ids), do: String.split(ids, ",", trim: true)

  @impl true
  def handle_event("validate", %{"place" => params}, socket) do
    {:noreply,
     assign(socket, form: to_form(params, as: :place), changes: socket.assigns.changes + 1)}
  end

  def handle_event("save", %{"place" => params}, socket),
    do: {:noreply, assign(socket, saved: params, form: to_form(params, as: :place))}

  def handle_event("reset", _params, socket),
    do: {:noreply, assign(socket, form: to_form(socket.assigns.initial, as: :place))}

  @impl true
  def render(assigns) do
    ~H"""
    <.form for={@form} id="place-form" phx-change="validate" phx-submit="save" class="max-w-xl">
      <.autocomplete field={@form[:customer_id]} label="Customer" resource={Customers} scope={@current_scope} clearable>
        <:result :let={result}>
          <span class="min-w-0 flex-1">
            <strong>{result.title}</strong> <span class="text-xs text-muted">{result.subtitle}</span>
          </span>
        </:result>
        <:selected :let={chosen}>{chosen.result && chosen.result.title}</:selected>
        <:loading :let={query}>Looking for “{query}”…</:loading>
        <:empty :let={query}>No customers matching “{query}”.</:empty>
        <:footer :let={query}>
          <.link id="create-customer" patch={"?" <> URI.encode_query(%{name: query})} class="text-primary">
            Create customer
          </.link>
        </:footer>
      </.autocomplete>

      <.autocomplete
        field={@form[:member_ids]}
        label="Account team"
        resource={Customers}
        scope={@current_scope}
        multiple
        clearable
        max_selected={5}
        min_chars={1}
        limit={10}
        placeholder="Search customers"
        hint="Choose up to five."
      />

      <.input
        field={@form[:country_id]}
        type="select"
        label="Country"
        prompt="Choose a country"
        options={[{"United States", "1"}, {"Canada", "2"}]}
      />

      <.autocomplete
        field={@form[:city_id]}
        label="City"
        resource={Cities}
        scope={@current_scope}
        filters={%{country_id: @form[:country_id].value}}
        disabled={@form[:country_id].value in [nil, ""]}
      />

      <.autocomplete
        field={@form[:city_ids]}
        label="Delivery cities"
        resource={Cities}
        scope={@current_scope}
        multiple
      />

      <.form_actions>
        <.button id="place-reset" type="button" variant="outline" phx-click="reset">Reset</.button>
        <.button id="place-save" type="submit" variant="primary">Save</.button>
      </.form_actions>
      <p id="place-changes" class="text-xs text-muted">{@changes}</p>
      <pre :if={@saved} id="place-saved" class="text-xs">{Jason.encode!(@saved)}</pre>
    </.form>
    """
  end
end

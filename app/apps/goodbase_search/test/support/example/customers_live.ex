defmodule GoodBase.SearchExample.CustomersLive do
  @moduledoc false
  use GoodBaseWeb, :live_view

  import Ecto.Query
  import GoodBase.SearchWeb.Components

  alias GoodBase.{Repo, Search}
  alias GoodBase.SearchExample.{Customers, CustomersPage, UnsavedCustomersPage}
  alias GoodBaseWeb.ViewsHook

  @per_page 3
  @labels %{"name" => "Name", "email" => "Email", "status" => "Status", "tier" => "Tier"}

  @impl true
  def mount(_params, _session, socket) do
    {page, segment} =
      case socket.assigns.live_action do
        :saved -> {CustomersPage, "customers"}
        :unsaved -> {UnsavedCustomersPage, "unsaved-customers"}
      end

    {:ok,
     socket
     |> assign(page_title: "Customers", active_nav: :customers, labels: @labels)
     |> ViewsHook.attach(page,
       path: &"/dashboard/accounts/#{&1.assigns.current_account.slug}/search-example/#{segment}",
       columns: @labels,
       filters: %{"status" => "Status", "tier" => "Tier"}
     )}
  end

  @impl true
  def handle_params(_params, _url, socket) do
    socket = ViewsHook.load(socket)
    state = socket.assigns.saved_views.state
    config = filter_config()
    {parsed, _other} = LiveFilter.from_params(state.filters, config)
    filters = Enum.filter(parsed, &(&1.operator in &1.config.operators))
    page = page_number(state.params["page"])

    socket =
      socket
      |> LiveFilter.init(config, filters)
      |> assign(page_number: page)

    case Search.normalize(Customers, state.text["q"], filters: typed(filters)) do
      {:ok, input} ->
        {rows, more?} = list(socket.assigns.current_scope, input, state.sort, page)
        {:noreply, assign(socket, customers: rows, more?: more?, search_errors: [])}

      {:error, {:validation, errors}} ->
        {:noreply, assign(socket, customers: [], more?: false, search_errors: messages(errors))}
    end
  end

  defp list(scope, input, sort, page) do
    query = Search.query(scope, Customers, input)

    query =
      case sort do
        "relevance.desc" -> Search.order_by_relevance(query, input, Customers)
        "name.desc" -> order_by(query, desc: :name, asc: :id)
        "newest.desc" -> order_by(query, desc: :id)
        _name_asc -> order_by(query, asc: :name, asc: :id)
      end

    rows = query |> limit(^(@per_page + 1)) |> offset(^((page - 1) * @per_page)) |> Repo.all()
    {Enum.take(rows, @per_page), length(rows) > @per_page}
  end

  defp filter_config do
    [
      LiveFilter.select(:status,
        label: "Status",
        operators: [:eq],
        options: [{"Open", "open"}, {"Closed", "closed"}],
        always_on: true
      ),
      LiveFilter.select(:tier,
        label: "Tier",
        operators: [:eq],
        options: [{"Enterprise", "enterprise"}, {"Standard", "standard"}],
        always_on: true
      )
    ]
  end

  defp typed(filters) do
    for %{field: field, value: value} <- filters,
        is_binary(value) and value != "",
        into: %{},
        do: {field, value}
  end

  defp messages(%{q: :too_long}), do: ["Search terms can be at most 500 characters."]
  defp messages(%{q: _}), do: ["That search term can't be used."]
  defp messages(_errors), do: ["Those filters can't be used."]

  defp page_number(value) do
    case Integer.parse(value || "") do
      {page, ""} when page > 1 -> page
      _other -> 1
    end
  end

  defp page_path(saved_views, page),
    do:
      saved_views.path <> "?" <> URI.encode_query(Map.put(saved_views.state.params, "page", page))

  @impl true
  def render(assigns) do
    ~H"""
    <div id="customers-page" class="space-y-4">
      <.header icon="hero-users">
        Customers
        <:actions>
          <div class="w-64">
            <.resource_search
              id="customer-jump"
              scope={@current_scope}
              resources={[Customers]}
              placeholder="Go to a customer"
            />
          </div>
        </:actions>
      </.header>
      <ViewsHook.bar id="customers" views={@saved_views} />
      <div class="flex flex-wrap items-start gap-2">
        <div class="w-full sm:w-72">
          <.search_input
            id="customer-search"
            value={@saved_views.state.text["q"]}
            on_change="view_text"
            label="Search customers"
            placeholder="Search customers"
            errors={@search_errors}
          />
        </div>
        <LiveFilter.bar filter={@livefilter} theme={:neutral} variant={:neutral} />
      </div>
      <.table id="customers" rows={@customers} row_id={&"customer-#{&1.id}"}>
        <:col
          :let={customer}
          :for={column <- @saved_views.state.columns}
          label={@labels[column]}
          sort={ViewsHook.sort(@saved_views, column)}
        >
          {Map.fetch!(customer, String.to_existing_atom(column))}
        </:col>
      </.table>
      <div class="flex items-center gap-2">
        <.button
          :if={@page_number > 1}
          id="customers-previous"
          size="sm"
          variant="outline"
          patch={page_path(@saved_views, @page_number - 1)}
        >
          Previous
        </.button>
        <span id="customers-page-number" class="font-mono text-xs text-muted">Page {@page_number}</span>
        <.button :if={@more?} id="customers-next" size="sm" variant="outline" patch={page_path(@saved_views, @page_number + 1)}>
          Next
        </.button>
      </div>
    </div>
    <ViewsHook.dialogs views={@saved_views} />
    """
  end
end

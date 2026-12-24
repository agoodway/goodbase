defmodule GoodBase.SearchWeb.Components do
  @moduledoc """
  Resource-aware search controls for Phoenix pages. Import this module next
  to the Goodbase pattern modules in the user app's `html_helpers`:

      import GoodBase.SearchWeb.Components

  and merge the Search hooks in `assets/js/user_app.js` (see
  `docs/features/search/README.md`).

    * `autocomplete/1` picks records of a `GoodBase.Search.Resource` for a
      form field. It needs no search handlers in the parent LiveView.
    * `resource_search/1` finds a record and navigates to its path.
    * `search_input/1` drives a listing's free-text term through the URL or
      a parent event.
    * `search_results/1`, `search_result/1` and `highlight/1` render
      results in custom layouts.

  `<.combobox>` stays the control for a local list of options.
  """
  use Phoenix.Component

  import GoodBaseWeb.CoreComponents, only: [icon: 1, translate_error: 1]

  alias GoodBase.SearchWeb.Picker
  alias GoodBaseWeb.Components.{Actions, Conversation, Status}

  @doc "A cited source marker for a passage returned by Search.retrieve/3."
  attr(:passage, :map, required: true)

  def passage_citation(assigns) do
    ~H"""
    <Conversation.citation
      index={@passage.citation}
      label={"Source #{@passage.citation}: #{display_title(@passage)}"}
      href={@passage.path}
    />
    """
  end

  @doc "Renders the numbered sources of a packed response."
  attr(:passages, :list, required: true)

  def passage_sources(assigns) do
    ~H"""
    <Conversation.citation_list :if={@passages != []}>
      <:source :for={row <- @passages} index={row.citation} title={display_title(row)} meta={row.section} href={row.path} />
    </Conversation.citation_list>
    """
  end

  @doc """
  Only emits the named event on click. The parent reads its current record or
  form value, calls `Search.similar/3`, then passes the result as `response`.
  Set `query` for duplicate checks. Reset the response when the seed changes.
  """
  attr(:id, :string, required: true)
  attr(:event, :string, required: true)
  attr(:query, :string, default: nil)
  attr(:min_chars, :integer, default: 30)
  attr(:debounce, :integer, default: 750)
  attr(:response, :any, default: nil)

  def related_records(assigns) do
    length = assigns.query && length(String.codepoints(String.trim(assigns.query)))

    assigns =
      assign(assigns,
        short: not is_nil(length) and length < assigns.min_chars,
        long: not is_nil(length) and length > 8000
      )

    ~H"""
    <section id={@id} class="space-y-2 text-sm" aria-live="polite">
      <Actions.button type="button" size="sm" variant="outline" phx-click={@event} phx-throttle={@debounce}
        phx-disable-with="Checking…" disabled={@short or @long or @response == :loading}>
        {if is_nil(@query), do: "Find related records", else: "Check for duplicates"}
      </Actions.button>
      <%= cond do %>
        <% @long -> %><p class="text-muted">Shorten the draft to 8,000 characters or fewer.</p>
        <% @short -> %><p class="text-muted">Enter at least {@min_chars} characters.</p>
        <% @response == :loading -> %><p>Checking…</p>
        <% match?({:error, _}, @response) -> %><Status.notice kind="error">Could not check matches. Try again.</Status.notice>
        <% match?({:ok, _}, @response) -> %>
          <% {:ok, response} = @response %>
          <Status.notice :if={response.partial} kind="warning">Some matches may be missing.</Status.notice>
          <.search_results id={@id <> "-results"} results={response.data}>
            <:result :let={row}>
              <.link :if={row.path} href={row.path} class="text-primary">{display_title(row)}</.link>
              <span :if={!row.path}>{display_title(row)}</span>
            </:result>
            <:empty>No matches found.</:empty>
          </.search_results>
        <% true -> %>
      <% end %>
    </section>
    """
  end

  @doc """
  Picks one or more records of `resource` visible to `scope` and submits
  their IDs with the form. Existing values are resolved to titles
  automatically.

  Pass a form `field`, or `id`, `name` and `value`. With `multiple`, chosen
  records show as removable chips and the field submits `name[]`, with a
  blank first so clearing every chip still submits.

  Suggestions use the resource's `profile` (`:typeahead` by default), start
  at `min_chars` (the profile's, or 2) and show `limit` results (the
  profile's, or 8), `debounce` milliseconds after typing stops. `filters`
  narrow both suggestions and the selection: when they change, the selected
  records are checked again and the ones a successful check no longer
  returns are removed, notifying the form once. A failed check keeps them.

  ## Slots

    * `:result` - one suggestion; `:let` receives the `GoodBase.Search.Result`
    * `:selected` - the chosen value or one chip; `:let` receives
      `%{id: id, result: result_or_nil}`, `result` nil until the ID is confirmed
    * `:empty` - no matches; `:let` receives the trimmed query
    * `:loading` - suggestions on the way; `:let` receives the trimmed query
    * `:footer` - below the suggestions, such as a create link; `:let`
      receives the trimmed query

  ## Examples

      <.autocomplete field={@form[:customer_id]} label="Customer"
        resource={MyApp.Search.Customers} scope={@current_scope} />

      <.autocomplete field={@form[:city_id]} label="City" resource={MyApp.Search.Cities}
        scope={@current_scope} filters={%{country_id: @form[:country_id].value}}
        disabled={is_nil(@form[:country_id].value)} />
  """
  attr(:id, :string, default: nil, doc: "required without `field`")
  attr(:field, Phoenix.HTML.FormField)
  attr(:name, :string, default: nil)
  attr(:value, :any, default: nil, doc: "an ID, or a list of IDs with `multiple`")
  attr(:label, :string, default: nil)
  attr(:resource, :atom, required: true)
  attr(:scope, :any, required: true)
  attr(:profile, :any, default: :typeahead)
  attr(:min_chars, :integer, default: nil)
  attr(:limit, :integer, default: nil)
  attr(:debounce, :integer, default: 200)
  attr(:multiple, :boolean, default: false)
  attr(:clearable, :boolean, default: false)
  attr(:disabled, :boolean, default: false)
  attr(:max_selected, :integer, default: nil)
  attr(:filters, :map, default: %{})
  attr(:highlight, :boolean, default: true)
  attr(:placeholder, :string, default: nil)
  attr(:hint, :string, default: nil)
  attr(:errors, :list, default: [])

  slot(:result)
  slot(:selected)
  slot(:empty)
  slot(:loading)
  slot(:footer)

  def autocomplete(%{field: %Phoenix.HTML.FormField{} = field} = assigns) do
    errors = if Phoenix.Component.used_input?(field), do: field.errors, else: []

    assigns
    |> assign(field: nil, id: assigns.id || field.id, name: field.name, value: field.value)
    |> assign(:errors, Enum.map(errors, &translate_error/1))
    |> autocomplete()
  end

  def autocomplete(assigns) do
    ~H"""
    <.live_component
      module={Picker}
      id={@id}
      mode={:select}
      name={@name}
      value={@value}
      label={@label}
      resources={[@resource]}
      scope={@scope}
      profile={@profile}
      min_chars={@min_chars}
      limit={@limit}
      debounce={@debounce}
      multiple={@multiple}
      clearable={@clearable}
      disabled={@disabled}
      max_selected={@max_selected}
      filters={@filters}
      highlight={@highlight}
      placeholder={@placeholder}
      hint={@hint}
      errors={@errors}
      result={@result}
      selected={@selected}
      empty={@empty}
      loading={@loading}
      footer={@footer}
    />
    """
  end

  @doc """
  Finds records of one or more `resources` visible to `scope` and navigates
  to the chosen one's path. Results without an internal path are left out.
  It selects nothing; use `autocomplete/1` for a form value.

      <.resource_search id="product-search" scope={@current_scope}
        resources={[MyApp.Search.Products, MyApp.Search.Categories]}
        placeholder="Find a product or category" />
  """
  attr(:id, :string, required: true)
  attr(:label, :string, default: nil)
  attr(:resources, :list, required: true)
  attr(:scope, :any, required: true)
  attr(:profile, :any, default: :listing)
  attr(:min_chars, :integer, default: nil)
  attr(:limit, :integer, default: 10)
  attr(:debounce, :integer, default: 200)
  attr(:highlight, :boolean, default: true)
  attr(:placeholder, :string, default: nil)

  slot(:result)
  slot(:empty)
  slot(:loading)
  slot(:footer)

  def resource_search(assigns) do
    ~H"""
    <.live_component
      module={Picker}
      id={@id}
      mode={:navigate}
      label={@label}
      resources={@resources}
      scope={@scope}
      profile={@profile}
      min_chars={@min_chars}
      limit={@limit}
      debounce={@debounce}
      highlight={@highlight}
      placeholder={@placeholder}
      result={@result}
      empty={@empty}
      loading={@loading}
      footer={@footer}
    />
    """
  end

  @doc """
  A listing's free-text search field.

  In URL mode (`patch`), typing replaces `param` (`q`) in the URL built from
  `patch` and `params`, drops it when blank, drops the pagination keys and
  keeps everything else, such as filters and sort. It replaces the browser
  history entry, so Back returns to the page before the search. The page's
  `handle_params/3` reads the term.

  In event mode (`on_change`), it pushes `on_change` to the parent with
  `%{param => term}` and leaves the URL alone. On a page with saved views
  (`GoodBaseWeb.ViewsHook`) that declares the parameter in
  `text_params/0`, pass `on_change="view_text"`: the hook keeps the
  filters, resets the page and replaces history.

      <.search_input id="customer-search" value={@params["q"]}
        patch={~p"/customers"} params={@params} />
      <.search_input id="modal-search" value={@query} on_change="search_customers" />
  """
  attr(:id, :string, required: true)
  attr(:value, :string, default: nil)
  attr(:param, :string, default: "q")
  attr(:patch, :string, default: nil, doc: "URL mode: the listing's path")
  attr(:params, :map, default: %{}, doc: "URL mode: the current query parameters")
  attr(:pagination, :list, default: ~w(page cursor after before))
  attr(:on_change, :string, default: nil, doc: "event mode: the parent's event")
  attr(:target, :any, default: nil)
  attr(:debounce, :integer, default: 300)
  attr(:label, :string, default: "Search")
  attr(:placeholder, :string, default: "Search")
  attr(:errors, :list, default: [])

  def search_input(assigns) do
    params =
      assigns.params
      |> Map.new(fn {key, value} -> {to_string(key), value} end)
      |> Map.drop([assigns.param | assigns.pagination])
      |> Map.filter(fn {_key, value} -> is_binary(value) end)

    assigns = assign(assigns, base_params: params)

    ~H"""
    <form
      id={"#{@id}-form"}
      role="search"
      class="ui-field mb-0 min-w-0 flex-1"
      phx-change={@on_change}
      phx-target={@target}
      phx-submit={@on_change}
    >
      <label for={@id} class="sr-only">{@label}</label>
      <div class={["ui-input ui-combobox-control", @errors != [] && "ui-input-error"]}>
        <.icon name="hero-magnifying-glass-mini" class="size-4 shrink-0 text-muted" />
        <input
          id={@id}
          type="search"
          name={@param}
          value={@value}
          placeholder={@placeholder}
          autocomplete="off"
          class="ui-combobox-input"
          aria-invalid={@errors != [] && "true"}
          aria-describedby={@errors != [] && "#{@id}-error-0"}
          phx-debounce={@on_change && @debounce}
          phx-hook={@patch && ".SearchInput"}
          data-patch={@patch}
          data-params={@patch && Jason.encode!(@base_params)}
          data-param={@param}
          data-debounce={@debounce}
        />
      </div>
      <p :for={{msg, index} <- Enum.with_index(@errors)} id={"#{@id}-error-#{index}"} class="ui-field-error">
        <.icon name="hero-exclamation-circle-mini" class="size-4 shrink-0" />
        {msg}
      </p>
    </form>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".SearchInput">
      export default {
        mounted() {
          this.el.addEventListener("input", (e) => {
            e.stopPropagation()
            if (this.composing) return
            clearTimeout(this.timer)
            this.timer = setTimeout(() => this.go(), Number(this.el.dataset.debounce || 300))
          })
          this.el.addEventListener("change", (e) => e.stopPropagation())
          this.el.addEventListener("compositionstart", () => { this.composing = true })
          this.el.addEventListener("compositionend", () => { this.composing = false; this.go() })
          this.el.form.addEventListener("submit", (e) => { e.preventDefault(); clearTimeout(this.timer); this.go() })
        },
        destroyed() { clearTimeout(this.timer) },
        go() {
          const params = new URLSearchParams(JSON.parse(this.el.dataset.params || "{}"))
          const term = this.el.value
          if (term.trim() !== "") params.set(this.el.dataset.param, term)
          const query = params.toString()
          const href = this.el.dataset.patch + (query ? `?${query}` : "")
          if (href === this.last) return
          this.last = href
          this.js().patch(href, {replace: true})
        }
      }
    </script>
    """
  end

  @doc """
  Renders results in a list, each through the `:result` slot (`:let` gets
  the `GoodBase.Search.Result`) or `search_result/1`.
  """
  attr(:id, :string, required: true)
  attr(:results, :list, required: true)
  slot(:result)
  slot(:empty)

  def search_results(assigns) do
    ~H"""
    <ul id={@id} class="divide-y divide-[var(--line)]">
      <li :for={result <- @results} id={"#{@id}-#{result.resource}-#{result.id}"} class="py-2">
        <%= if @result != [] do %>
          {render_slot(@result, result)}
        <% else %>
          <.search_result result={result} />
        <% end %>
      </li>
      <li :if={@results == [] && @empty != []} id={"#{@id}-empty"} class="py-2 text-muted">
        {render_slot(@empty)}
      </li>
    </ul>
    """
  end

  defp display_title(row) do
    if String.trim(row.title || "") == "", do: Map.get(row, :source_id) || row.id, else: row.title
  end

  @doc "Renders a result's title and subtitle with highlights, and its badge."
  attr(:result, :any, required: true)
  attr(:highlight, :boolean, default: true)

  def search_result(assigns) do
    ~H"""
    <span class="flex min-w-0 flex-1 items-center gap-2">
      <.icon :if={@result.icon} name={@result.icon} class="size-4 shrink-0 text-muted" />
      <span class="min-w-0 flex-1">
        <span class="block truncate">
          <.highlight text={display_title(@result)} matches={@highlight && @result.highlights[:title]} />
        </span>
        <span :if={@result.subtitle} class="block truncate text-xs text-muted">
          <.highlight text={@result.subtitle} matches={@highlight && @result.highlights[:subtitle]} />
        </span>
      </span>
      <span :if={@result.badge} class="shrink-0 font-mono text-xs text-muted">{@result.badge}</span>
    </span>
    """
  end

  @doc """
  Renders `text` with each of `matches` (half-open UTF-8 byte ranges, as
  `GoodBase.Search.Result.highlights` holds them) marked. The text is
  escaped, never trusted as HTML. Overlapping ranges merge; a range outside
  the text or splitting a character leaves the text unmarked.
  """
  attr(:text, :string, default: nil)
  attr(:matches, :any, default: nil)

  def highlight(assigns) do
    assigns = assign(assigns, :segments, segments(assigns.text, assigns.matches))

    ~H"""
    <span><%= for {marked?, part} <- @segments do %><%= if marked? do %><mark class="bg-transparent font-semibold text-primary">{part}</mark><% else %>{part}<% end %><% end %></span>
    """
  end

  @doc false
  def segments(nil, _matches), do: []
  def segments(text, matches) when not is_list(matches) or matches == [], do: [{false, text}]

  def segments(text, matches) do
    size = byte_size(text)

    ranges =
      matches
      |> Enum.map(&{&1[:start] || &1["start"], &1[:end] || &1["end"]})
      |> Enum.sort()
      |> Enum.reduce([], fn
        {s, e}, acc
        when not (is_integer(s) and is_integer(e) and s >= 0 and s < e and e <= size) ->
          throw({:invalid, acc})

        {s, e}, [{ps, pe} | rest] when s <= pe ->
          [{ps, max(pe, e)} | rest]

        range, acc ->
          [range | acc]
      end)
      |> Enum.reverse()

    {parts, last} =
      Enum.flat_map_reduce(ranges, 0, fn {s, e}, at ->
        {[{false, binary_part(text, at, s - at)}, {true, binary_part(text, s, e - s)}], e}
      end)

    parts =
      Enum.reject(parts ++ [{false, binary_part(text, last, size - last)}], &(elem(&1, 1) == ""))

    if Enum.all?(parts, &String.valid?(elem(&1, 1))), do: parts, else: [{false, text}]
  catch
    {:invalid, _} -> [{false, text}]
  end
end

defmodule GoodBase.SearchWeb.Picker do
  @moduledoc """
  The LiveComponent behind `GoodBase.SearchWeb.Components.autocomplete/1`
  (`mode: :select`) and `resource_search/1` (`mode: :navigate`). Use those
  function components rather than this module.

  It owns the search state. Suggestions carry a generation that every query,
  scope or filter change advances; a late reply for an older one is
  dropped, and options from an older one can't be chosen. Selected IDs are
  confirmed with `GoodBase.Search.resolve/4` in batches under one
  resolution generation. Only a resolution whose every batch succeeds
  removes IDs, and only those it confirms absent. A failure keeps them and
  offers a retry. A change of scope, resource, profile or filters hides
  previously confirmed titles until the new check completes.
  """
  use Phoenix.LiveComponent

  import GoodBaseWeb.CoreComponents, only: [icon: 1]
  import GoodBaseWeb.Components.Actions, only: [popover: 1]
  import GoodBase.SearchWeb.Components, only: [search_result: 1]

  alias GoodBase.Search
  alias GoodBaseWeb.CommandPalette.Command
  alias Phoenix.LiveView.JS

  @defaults %{
    name: nil,
    value: nil,
    label: nil,
    profile: :typeahead,
    min_chars: nil,
    limit: nil,
    debounce: 200,
    multiple: false,
    clearable: false,
    disabled: false,
    max_selected: nil,
    filters: %{},
    highlight: true,
    placeholder: nil,
    hint: nil,
    errors: [],
    result: [],
    selected: [],
    empty: [],
    loading: [],
    footer: []
  }

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       chosen: [],
       labels: %{},
       parent_value: :unset,
       context: nil,
       query: "",
       results: [],
       status: :idle,
       gen: 0,
       message: nil,
       resolution: nil,
       resolve_status: :ok,
       notice: nil
     )}
  end

  @impl true
  def update(assigns, socket) do
    previous = socket.assigns
    {value, assigns} = Map.pop(Map.merge(@defaults, assigns), :value)
    socket = assign(socket, assigns)
    c = changes(socket.assigns, previous, value)

    socket =
      socket
      |> assign(
        context: c.context,
        config_error: config_error(socket.assigns),
        min: min_chars(socket.assigns),
        input_name: input_name(socket.assigns)
      )
      |> apply_changes(c)

    {:ok, if(resolve?(socket.assigns, c), do: resolve(socket), else: socket)}
  end

  defp changes(a, previous, value) do
    first? = previous.context == nil
    context = {a.scope, a.resources, a.profile, a.filters}
    values = if a.mode == :select, do: values(value), else: []

    %{
      first?: first?,
      context: context,
      values: values,
      context?: not first? and context != previous.context,
      parent?: a.mode == :select and values != previous.parent_value
    }
  end

  defp apply_changes(socket, c) do
    socket =
      if c.parent?,
        do: socket |> select_ids(c.values) |> assign(:parent_value, c.values),
        else: socket

    if c.context?, do: socket |> assign(labels: %{}, results: []) |> suggest(), else: socket
  end

  defp resolve?(%{mode: :select} = a, c) do
    unlabeled? = Enum.any?(a.chosen, &(not Map.has_key?(a.labels, &1)))
    c.first? or c.context? or (c.parent? and (unlabeled? or a.resolve_status != :ok))
  end

  defp resolve?(_a, _c), do: false

  defp input_name(%{multiple: true, name: name}), do: "#{name}[]"
  defp input_name(%{name: name}), do: name

  @impl true
  def handle_event("query", %{"q" => q}, socket) when is_binary(q),
    do: {:noreply, socket |> assign(query: String.trim(q), notice: nil) |> suggest()}

  def handle_event("select", %{"id" => key, "gen" => gen, "q" => q}, socket) when is_binary(q) do
    a = socket.assigns

    with true <- a.status == :ok and gen == to_string(a.gen) and not a.disabled,
         true <- String.trim(q) == a.query,
         %{} = result <- Enum.find(a.results, &(key(a.mode, &1) == key)) do
      case a.mode do
        :navigate -> {:noreply, push_navigate(socket, to: result.path)}
        :select -> {:noreply, choose(socket, result)}
      end
    else
      _stale -> {:noreply, socket}
    end
  end

  def handle_event("remove", %{"id" => id}, socket),
    do: {:noreply, change(socket, List.delete(socket.assigns.chosen, id))}

  def handle_event("remove_last", _params, socket) do
    case socket.assigns.chosen do
      [] -> {:noreply, socket}
      chosen -> {:noreply, change(socket, Enum.drop(chosen, -1))}
    end
  end

  def handle_event("clear", _params, socket), do: {:noreply, change(socket, [])}
  def handle_event("retry", _params, socket), do: {:noreply, resolve(socket)}
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def handle_async(:suggest, {:ok, {gen, reply}}, socket) do
    if gen == socket.assigns.gen,
      do: {:noreply, suggested(socket, reply)},
      else: {:noreply, socket}
  end

  def handle_async(:suggest, {:exit, _reason}, socket) do
    if socket.assigns.status == :loading,
      do: {:noreply, assign(socket, status: :error)},
      else: {:noreply, socket}
  end

  def handle_async({:resolve, index}, {:ok, {gen, reply}}, socket) do
    case socket.assigns.resolution do
      %{gen: ^gen} = resolution -> {:noreply, resolved(socket, resolution, index, reply)}
      _older -> {:noreply, socket}
    end
  end

  def handle_async({:resolve, index}, {:exit, _reason}, socket) do
    case socket.assigns.resolution do
      %{batches: batches, done: done} when index < batches and not is_map_key(done, index) ->
        {:noreply, assign(socket, resolve_status: :failed)}

      _other ->
        {:noreply, socket}
    end
  end

  defp suggest(socket) do
    socket = socket |> cancel_async(:suggest) |> update(:gen, &(&1 + 1))
    a = socket.assigns

    cond do
      a.config_error ->
        assign(socket, status: :invalid, results: [], message: a.config_error)

      a.disabled or length(String.codepoints(a.query)) < a.min ->
        assign(socket, status: :idle, results: [])

      true ->
        start_suggest(socket)
    end
  end

  defp start_suggest(socket) do
    %{gen: gen, scope: scope, query: term, mode: mode, resources: resources, filters: filters} =
      a = socket.assigns

    opts =
      [profile: a.profile, highlight: a.highlight] ++
        given(limit: a.limit, min_chars: a.min_chars)

    socket
    |> assign(status: :loading)
    |> start_async(:suggest, fn ->
      reply =
        case mode do
          :select ->
            Search.suggest(scope, term, [resource: hd(resources), filters: filters] ++ opts)

          :navigate ->
            Search.search(scope, term, [resources: resources] ++ opts)
        end

      {gen, reply}
    end)
  end

  defp suggested(socket, {:ok, response}) do
    results =
      if socket.assigns.mode == :navigate,
        do: Enum.filter(response.results, &Command.internal_path?(&1.path)),
        else: response.results

    assign(socket, status: :ok, results: results)
  end

  defp suggested(socket, {:error, {:validation, errors}}),
    do: assign(socket, status: :invalid, results: [], message: validation_message(errors))

  defp suggested(socket, {:error, _reason}), do: assign(socket, status: :error, results: [])

  defp choose(socket, result) do
    %{chosen: chosen, multiple: multiple, max_selected: max} = socket.assigns

    cond do
      multiple and result.id in chosen ->
        change(socket, List.delete(chosen, result.id))

      multiple && max && length(chosen) >= max ->
        assign(socket, notice: "You can choose up to #{max}.")

      true ->
        socket
        |> update(:labels, &Map.put(&1, result.id, result))
        |> change(if(multiple, do: chosen ++ [result.id], else: [result.id]))
    end
  end

  defp select_ids(socket, chosen),
    do:
      assign(socket, chosen: chosen, labels: Map.take(socket.assigns.labels, chosen), notice: nil)

  defp change(socket, chosen),
    do: socket |> select_ids(chosen) |> notify() |> restart_pending_resolution()

  defp restart_pending_resolution(%{assigns: %{resolve_status: :ok}} = socket), do: socket
  defp restart_pending_resolution(socket), do: resolve(socket)

  defp notify(socket), do: push_event(socket, "gb-search:changed", %{id: socket.assigns.id})

  defp resolve(socket) do
    a = socket.assigns
    previous = a.resolution || %{gen: 0, batches: 0}
    socket = Enum.reduce(0..(previous.batches - 1)//1, socket, &cancel_async(&2, {:resolve, &1}))
    gen = previous.gen + 1

    cond do
      a.chosen == [] ->
        assign(socket,
          resolution: %{gen: gen, ids: [], batches: 0, done: %{}},
          resolve_status: :ok
        )

      a.config_error ->
        assign(socket,
          resolution: %{gen: gen, ids: a.chosen, batches: 0, done: %{}},
          resolve_status: :failed
        )

      true ->
        start_resolve(socket, gen)
    end
  end

  defp start_resolve(socket, gen) do
    %{scope: scope, resources: [resource], chosen: ids, profile: profile, filters: filters} =
      socket.assigns

    batches = Enum.chunk_every(ids, min(100, Search.Limits.get(:resolve_max)))

    socket =
      batches
      |> Enum.with_index()
      |> Enum.reduce(socket, fn {batch, index}, socket ->
        start_async(socket, {:resolve, index}, fn ->
          {gen, Search.resolve(scope, resource, batch, profile: profile, filters: filters)}
        end)
      end)

    assign(socket,
      resolution: %{gen: gen, ids: ids, batches: length(batches), done: %{}},
      resolve_status: :pending
    )
  end

  defp resolved(socket, resolution, index, {:ok, %{results: results, partial?: false}}) do
    resolution = %{resolution | done: Map.put(resolution.done, index, Enum.map(results, & &1.id))}
    labels = Map.merge(socket.assigns.labels, Map.new(results, &{&1.id, &1}))
    socket = assign(socket, resolution: resolution, labels: labels)

    if socket.assigns.resolve_status == :pending and
         map_size(resolution.done) == resolution.batches,
       do: commit(socket, resolution),
       else: socket
  end

  defp resolved(socket, _resolution, _index, _failure),
    do: assign(socket, resolve_status: :failed)

  defp commit(socket, resolution) do
    present = resolution.done |> Map.values() |> List.flatten() |> MapSet.new()

    absent = Enum.reject(resolution.ids, &MapSet.member?(present, &1))
    socket = assign(socket, resolve_status: :ok, resolution: %{gen: resolution.gen, batches: 0})

    if absent == [],
      do: socket,
      else: socket |> select_ids(socket.assigns.chosen -- absent) |> notify()
  end

  defp values(nil), do: []
  defp values(value) when is_list(value), do: value |> Enum.flat_map(&values/1) |> Enum.uniq()
  defp values(%{id: id}), do: values(id)
  defp values(""), do: []
  defp values(value) when is_binary(value) or is_integer(value), do: [to_string(value)]
  defp values(_other), do: []

  defp config_error(%{resources: resources} = a) do
    filters = if a.mode == :select, do: a.filters, else: %{}

    Enum.find_value(resources, fn resource ->
      case Search.normalize(resource, nil, filters: filters, profile: a.profile) do
        {:ok, _input} -> nil
        {:error, {:validation, errors}} -> validation_message(errors)
      end
    end)
  end

  defp min_chars(%{min_chars: min}) when is_integer(min), do: min

  defp min_chars(%{resources: [resource | _], profile: profile, mode: mode}) do
    configured =
      Enum.find_value(resource.__search__().profiles, fn {key, opts} ->
        if profile in [key, Atom.to_string(key)], do: opts.min_chars
      end)

    configured || if(mode == :navigate, do: 1, else: 2)
  end

  defp validation_message(%{q: :too_long}), do: "Search terms can be at most 500 characters."
  defp validation_message(%{q: _}), do: "That search term can't be used."
  defp validation_message(%{profile: _}), do: "This search uses an unknown profile."

  defp validation_message(errors),
    do:
      "This search can't run: invalid #{errors |> Map.keys() |> Enum.map_join(", ", &to_string/1)}."

  defp given(opts), do: Enum.reject(opts, &is_nil(elem(&1, 1)))

  defp key(:navigate, result), do: "#{result.resource}:#{result.id}"
  defp key(:select, result), do: result.id

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns,
        single: if(!assigns.multiple, do: assigns.labels[List.first(assigns.chosen)]),
        group_labels: Map.new(assigns.resources, &{&1.__search__().name, &1.__search__().label}),
        announcement: announcement(assigns),
        placeholder_text: assigns.placeholder || placeholder(assigns)
      )

    ~H"""
    <div id={"#{@id}-picker"} class="ui-field">
      <label :if={@label} for={@id} class="ui-field-label">{@label}</label>
      <div
        id={"#{@id}-search"}
        class="ui-combobox"
        phx-hook=".Autocomplete"
        phx-target={@myself}
        data-component={@id}
        data-mode={@mode}
        data-multiple={@multiple && "true"}
        data-debounce={@debounce}
        data-generation={@gen}
        data-query={@query}
        data-label={@single && @single.title}
      >
        <div
          id={"#{@id}-control"}
          class={[
            "ui-input ui-combobox-control",
            @errors != [] && "ui-input-error",
            @disabled && "ui-combobox-disabled"
          ]}
        >
          <.icon :if={@mode == :navigate} name="hero-magnifying-glass-mini" class="size-4 shrink-0 text-muted" />
          <span :if={@multiple} id={"#{@id}-chips"} class="contents">
            <span :for={id <- @chosen} id={"#{@id}-chip-#{id}"} class="ui-combobox-chip" data-id={id}>
              <.chosen_label id={id} result={@labels[id]} slot={@selected} status={@resolve_status} />
              <button
                type="button"
                data-remove={id}
                aria-label={"Remove #{chip_name(@labels[id], id)}"}
                disabled={@disabled}
              >
                <.icon name="hero-x-mark-mini" class="size-3" />
              </button>
            </span>
          </span>
          <span :if={!@multiple && @selected != [] && @chosen != []} id={"#{@id}-current"} class="sr-only">
            <.chosen_label id={hd(@chosen)} result={@single} slot={@selected} status={@resolve_status} />
          </span>
          <input
            id={@id}
            type="text"
            role="combobox"
            autocomplete="off"
            aria-autocomplete="list"
            aria-expanded="false"
            aria-controls={"#{@id}-listbox"}
            aria-invalid={@errors != [] && "true"}
            aria-describedby={described_by(assigns)}
            value={if(@multiple || @mode == :navigate, do: @query, else: @single && @single.title)}
            placeholder={@placeholder_text}
            disabled={@disabled}
            data-autocomplete-input
            class="ui-combobox-input"
            phx-mounted={JS.ignore_attributes(["aria-expanded", "aria-activedescendant"])}
          />
          <button
            :if={@clearable && @chosen != []}
            type="button"
            data-clear
            aria-label={"Clear #{@label || "choice"}"}
            class="ui-combobox-clear"
            disabled={@disabled}
          >
            <.icon name="hero-x-mark-mini" class="size-4" />
          </button>
          <span :if={@status == :loading} class="hero-arrow-path-mini size-4 shrink-0 animate-spin text-muted" aria-hidden="true" />
          <.icon :if={@mode == :select && @status != :loading} name="hero-chevron-up-down-mini" class="ui-combobox-caret size-4" />
        </div>
        <span :if={@mode == :select} id={"#{@id}-values"} data-autocomplete-values class="hidden">
          <input :if={@multiple} type="hidden" name={@input_name} value="" />
          <input :if={!@multiple && @chosen == []} type="hidden" name={@input_name} value="" />
          <input :for={id <- @chosen} type="hidden" name={@input_name} value={id} />
        </span>
        <.popover
          id={"#{@id}-panel"}
          for={"#{@id}-control"}
          role={nil}
          arrow={false}
          width="trigger"
          class="ui-combobox-panel"
        >
          <ul
            id={"#{@id}-listbox"}
            role="listbox"
            aria-label={@label || @placeholder_text}
            aria-multiselectable={@multiple && "true"}
            aria-busy={@status == :loading && "true"}
          >
            <%= for {result, index} <- Enum.with_index(@results) do %>
              <li
                :if={@mode == :navigate && length(@resources) > 1 && group_start?(@results, index)}
                id={"#{@id}-group-#{result.resource}"}
                role="presentation"
                class="px-2.5 pt-2 pb-1 font-mono text-xs uppercase text-muted"
              >
                {@group_labels[result.resource]}
              </li>
              <li
                id={"#{@id}-option-#{index}"}
                role="option"
                aria-selected={to_string(result.id in @chosen)}
                aria-disabled={@status == :loading && "true"}
                data-id={key(@mode, result)}
                data-generation={@gen}
                data-label={result.title}
                class={["ui-combobox-option", @status == :loading && "opacity-60"]}
              >
                <%= if @result != [] do %>
                  {render_slot(@result, result)}
                <% else %>
                  <.search_result result={result} highlight={@highlight} />
                <% end %>
                <.icon :if={@mode == :select} name="hero-check-mini" class="ui-combobox-check size-4" />
              </li>
            <% end %>
          </ul>
          <p :if={@status == :loading && @results == []} id={"#{@id}-loading"} class="ui-combobox-empty">
            <%= if @loading != [] do %>
              {render_slot(@loading, @query)}
            <% else %>
              Searching…
            <% end %>
          </p>
          <p :if={@status == :ok && @results == []} id={"#{@id}-empty"} class="ui-combobox-empty">
            <%= if @empty != [] do %>
              {render_slot(@empty, @query)}
            <% else %>
              No matches.
            <% end %>
          </p>
          <p :if={@status == :error} id={"#{@id}-failed"} class="ui-combobox-empty text-error">
            Search failed. Try again.
          </p>
          <p :if={@status == :invalid} id={"#{@id}-invalid"} class="ui-combobox-empty text-error">
            {@message}
          </p>
          <p :if={@status == :idle} id={"#{@id}-prompt"} class="ui-combobox-empty">
            Type at least {@min} {if @min == 1, do: "character", else: "characters"}.
          </p>
          <div :if={@footer != []} id={"#{@id}-footer"} class="mt-1 border-t border-[var(--line)] px-2.5 py-2">
            {render_slot(@footer, @query)}
          </div>
        </.popover>
        <p id={"#{@id}-announcement"} class="sr-only" role="status" aria-live="polite">{@announcement}</p>
      </div>
      <p :if={@mode == :select && @resolve_status == :failed} id={"#{@id}-unconfirmed"} class="ui-field-error">
        <.icon name="hero-exclamation-circle-mini" class="size-4 shrink-0" />
        The current selection couldn't be checked.
        <button
          id={"#{@id}-retry"}
          type="button"
          phx-click="retry"
          phx-target={@myself}
          class="font-medium underline"
        >
          Retry
        </button>
      </p>
      <p :if={@config_error && !@disabled && @mode == :select} id={"#{@id}-config"} class="ui-field-error">
        <.icon name="hero-exclamation-circle-mini" class="size-4 shrink-0" />
        {@config_error}
      </p>
      <p :if={@notice} id={"#{@id}-notice"} class="ui-field-hint">{@notice}</p>
      <p :if={@hint} id={"#{@id}-hint"} class="ui-field-hint">{@hint}</p>
      <p :for={{msg, index} <- Enum.with_index(@errors)} id={"#{@id}-error-#{index}"} class="ui-field-error">
        <.icon name="hero-exclamation-circle-mini" class="size-4 shrink-0" />
        {msg}
      </p>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Autocomplete">
      export default {
        mounted() {
          this.input = this.el.querySelector("[data-autocomplete-input]")
          this.panel = this.el.querySelector("[popover]")
          this.composing = false
          this.sent = this.el.dataset.query
          this.isolateTypedInput()
          this.el.addEventListener("focusout", (e) => {
            if (!this.el.contains(e.relatedTarget)) this.close()
          })
          this.input.addEventListener("keydown", (e) => this.key(e))
          this.input.addEventListener("click", () => this.open())
          this.panel.addEventListener("mousedown", (e) => { if (e.target.closest("[role=option]")) e.preventDefault() })
          this.panel.addEventListener("click", (e) => {
            const option = e.target.closest("[role=option]")
            if (option) this.choose(option)
          })
          this.el.addEventListener("click", (e) => {
            const remove = e.target.closest("[data-remove]")
            if (remove && !remove.disabled) { this.push("remove", {id: remove.dataset.remove}); this.input.focus() }
            const clear = e.target.closest("[data-clear]")
            if (clear && !clear.disabled) {
              this.push("clear", {})
              if (this.el.dataset.multiple !== "true") {
                this.input.value = ""
                this.send()
              }
              this.input.focus()
            }
          })
          this.panel.addEventListener("toggle", (e) => {
            if (e.target !== this.panel) return
            const open = e.newState === "open"
            this.input.setAttribute("aria-expanded", String(open))
            if (open) this.highlight(this.options()[0] || null)
            else { this.highlight(null); this.editing = false; this.syncSingleLabel() }
          })
          this.handleEvent("gb-search:changed", ({id}) => {
            if (id !== this.el.dataset.component) return
            const hidden = this.el.querySelector("[data-autocomplete-values] input")
            if (hidden) hidden.dispatchEvent(new Event("input", {bubbles: true}))
          })
        },

        isolateTypedInput() {
          this.input.addEventListener("input", (e) => {
            e.stopPropagation()
            this.editing = true
            this.open()
            this.highlight(this.options()[0] || null)
            if (!this.composing) this.schedule()
          })
          this.input.addEventListener("change", (e) => e.stopPropagation())
          this.input.addEventListener("compositionstart", () => { this.composing = true; clearTimeout(this.timer) })
          this.input.addEventListener("compositionend", () => { this.composing = false; this.schedule() })
        },

        updated() {
          const open = this.isOpen()
          if (!this.editing) this.syncSingleLabel()
          const kept = this.activeId && document.getElementById(this.activeId)
          this.highlight(open ? (kept && this.selectable(kept) ? kept : this.options()[0] || null) : null)
        },

        destroyed() { clearTimeout(this.timer) },

        push(event, payload) { this.pushEventTo(this.el, event, payload) },
        selectable(o) {
          return !this.composing && this.input.value.trim() === this.el.dataset.query &&
            o.getAttribute("aria-disabled") !== "true" && o.dataset.generation === this.el.dataset.generation
        },
        options() { return [...this.panel.querySelectorAll("[role=option]")].filter((o) => this.selectable(o)) },
        isOpen() { return this.panel.matches(":popover-open") },
        open() { if (!this.input.disabled && !this.isOpen()) this.panel.showPopover() },
        close() { if (this.isOpen()) this.panel.hidePopover() },

        schedule() {
          clearTimeout(this.timer)
          this.timer = setTimeout(() => this.send(), Number(this.el.dataset.debounce || 200))
        },

        send() {
          const q = this.input.value
          if (q === this.sent) return
          this.sent = q
          this.push("query", {q})
        },

        key(e) {
          if (e.isComposing || this.composing) return
          const list = this.options()
          const at = list.indexOf(this.active)
          if (e.key === "ArrowDown" || e.key === "ArrowUp") {
            e.preventDefault()
            this.open()
            if (list.length === 0) return
            const step = e.key === "ArrowDown" ? 1 : -1
            this.highlight(at < 0 ? list[step > 0 ? 0 : list.length - 1] : list[(at + step + list.length) % list.length])
          } else if (e.key === "Enter" && this.isOpen()) {
            e.preventDefault()
            if (this.active) this.choose(this.active)
          } else if (e.key === "Backspace" && this.el.dataset.multiple === "true" && this.input.value === "") {
            this.push("remove_last", {})
          }
        },

        highlight(option) {
          this.panel.querySelectorAll("[data-active]").forEach((o) => o.removeAttribute("data-active"))
          this.active = option
          this.activeId = option ? option.id : null
          if (option) {
            option.setAttribute("data-active", "true")
            option.scrollIntoView({block: "nearest"})
            this.input.setAttribute("aria-activedescendant", option.id)
          } else {
            this.input.removeAttribute("aria-activedescendant")
          }
        },

        choose(option) {
          if (!this.selectable(option)) return
          this.push("select", {id: option.dataset.id, gen: option.dataset.generation, q: this.input.value})
          if (this.el.dataset.multiple === "true") return
          if (this.el.dataset.mode === "select") this.el.dataset.label = option.dataset.label || ""
          this.close()
        },

        syncSingleLabel() {
          if (this.el.dataset.mode !== "select" || this.el.dataset.multiple === "true") return
          clearTimeout(this.timer)
          this.input.value = this.el.dataset.label || ""
        }
      }
    </script>
    </div>
    """
  end

  attr(:id, :string, required: true)
  attr(:result, :any, required: true)
  attr(:slot, :list, required: true)
  attr(:status, :atom, required: true)

  defp chosen_label(assigns) do
    ~H"""
    <%= cond do %>
      <% @slot != [] -> %>
        {render_slot(@slot, %{id: @id, result: @result})}
      <% @result -> %>
        {@result.title}
      <% @status == :pending -> %>
        <span class="text-muted">Loading…</span>
      <% true -> %>
        <span class="text-muted">Unconfirmed</span>
    <% end %>
    """
  end

  defp chip_name(nil, _id), do: "unconfirmed choice"
  defp chip_name(result, _id), do: result.title

  defp group_start?(_results, 0), do: true

  defp group_start?(results, index),
    do: Enum.at(results, index - 1).resource != Enum.at(results, index).resource

  defp described_by(a) do
    ids =
      [
        a.resolve_status == :failed && a.mode == :select && "#{a.id}-unconfirmed",
        a.hint && "#{a.id}-hint"
        | for({_msg, index} <- Enum.with_index(a.errors), do: "#{a.id}-error-#{index}")
      ]
      |> Enum.filter(& &1)

    if ids == [], do: nil, else: Enum.join(ids, " ")
  end

  defp placeholder(%{mode: :navigate}), do: "Search"

  defp placeholder(%{resources: [resource | _]}),
    do: "Search #{String.downcase(resource.__search__().label)}"

  defp announcement(%{status: :loading}), do: "Searching…"
  defp announcement(%{status: :error}), do: "Search failed."
  defp announcement(%{status: :invalid, message: message}), do: message
  defp announcement(%{status: :ok, results: []}), do: "No matches."
  defp announcement(%{status: :ok, results: [_]}), do: "1 result."
  defp announcement(%{status: :ok, results: results}), do: "#{length(results)} results."
  defp announcement(_assigns), do: nil
end

defmodule GoodBaseWeb.CommandPaletteLive do
  @moduledoc """
  Sticky LiveView that powers the signed-in ⌘K / Ctrl+K command palette across
  every layout (`app`, `dashboard`, and `admin`).

  Mounted from `root.html.heex` only when a user is signed in. All command
  loading, filtering, search execution, and choice lookup happen on the server;
  the colocated `.CommandPalette` hook owns the keyboard shortcut, highlight
  navigation, focus restoration, and 150 ms search debounce.
  """
  use GoodBaseWeb, :live_view

  require Logger

  alias GoodBase.{AccountContext, Accounts}
  alias GoodBase.Accounts.{Impersonation, Scope}
  alias GoodBaseWeb.CommandPalette
  alias GoodBaseWeb.CommandPalette.{Command, Context}
  alias GoodBaseWeb.Impersonating

  on_mount {GoodBaseWeb.UserAuth, :mount_current_scope}

  @impl true
  def mount(_params, session, socket) do
    socket =
      socket
      |> assign(
        user_token: session["user_token"],
        open?: false,
        query: "",
        query_seq: 0,
        has_live_view?: true,
        context: nil,
        commands: [],
        search_results: %{},
        search_tasks: [],
        groups: [],
        entries_by_key: %{},
        searching?: false
      )

    {:ok, socket, layout: false}
  end

  @impl true
  def terminate(_reason, socket) do
    CommandPalette.cancel_searches(socket.assigns[:search_tasks] || [])
    :ok
  end

  @impl true
  def handle_event("open", params, socket) do
    case refresh_session_scope(socket) do
      {nil, _row} ->
        {:noreply, socket}

      {%Scope{user: nil}, _row} ->
        {:noreply, socket}

      {%Scope{} = base_scope, impersonation_row} ->
        CommandPalette.cancel_searches(socket.assigns.search_tasks)

        slug = normalize_slug(params["account_slug"])
        has_live_view? = params["has_live_view"] != false
        {scope, account} = resolve_account_scope(base_scope, impersonation_row, slug)
        context = %Context{scope: scope, account: account}
        commands = CommandPalette.load_commands(context)

        socket =
          socket
          |> assign(
            current_scope: base_scope,
            impersonation: impersonation_row,
            open?: true,
            query: "",
            query_seq: socket.assigns.query_seq + 1,
            has_live_view?: has_live_view?,
            context: context,
            commands: commands,
            search_results: %{},
            search_tasks: [],
            searching?: false
          )
          |> rebuild_view()

        {:noreply, socket}
    end
  end

  def handle_event("close", _params, socket) do
    {:noreply, close_palette(socket)}
  end

  def handle_event("search", %{"query" => query}, %{assigns: %{open?: true}} = socket)
      when is_binary(query) do
    CommandPalette.cancel_searches(socket.assigns.search_tasks)
    seq = socket.assigns.query_seq + 1

    handles =
      CommandPalette.start_search(query, socket.assigns.context, self(), seq)

    socket =
      socket
      |> assign(
        query: query,
        query_seq: seq,
        search_results: %{},
        search_tasks: handles,
        searching?: handles != []
      )
      |> rebuild_view()

    {:noreply, socket}
  end

  def handle_event("search", _params, socket), do: {:noreply, socket}

  def handle_event("select", %{"id" => key}, %{assigns: %{open?: true}} = socket)
      when is_binary(key) do
    case Map.fetch(socket.assigns.entries_by_key, key) do
      {:ok, %Command{} = command} ->
        context = socket.assigns.context
        has_live_view? = socket.assigns.has_live_view?
        socket = close_palette(socket)
        {:noreply, execute_command(socket, command, context, has_live_view?)}

      :error ->
        {:noreply, socket}
    end
  end

  def handle_event("select", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_info(
        {:command_palette_search_result, seq, provider_index, entries},
        %{assigns: %{open?: true, query_seq: seq}} = socket
      ) do
    {done, remaining} =
      Enum.split_with(socket.assigns.search_tasks, &(&1.index == provider_index))

    Enum.each(done, &finish_search_handle/1)

    search_results = Map.put(socket.assigns.search_results, provider_index, entries)

    socket =
      socket
      |> assign(
        search_results: search_results,
        search_tasks: remaining,
        searching?: remaining != []
      )
      |> rebuild_view()

    {:noreply, socket}
  end

  def handle_info({:command_palette_search_result, _seq, _provider_index, _entries}, socket) do
    {:noreply, socket}
  end

  def handle_info(
        {:command_palette_search_timeout, seq, provider_index, pid},
        %{assigns: %{open?: true, query_seq: seq}} = socket
      ) do
    {timed_out, remaining} =
      Enum.split_with(
        socket.assigns.search_tasks,
        &(&1.index == provider_index and &1.pid == pid)
      )

    Enum.each(timed_out, fn handle ->
      Logger.warning("command_palette: #{inspect(handle.provider)}.search/2 timed out")
      CommandPalette.cancel_search(handle)
    end)

    {:noreply, assign(socket, search_tasks: remaining, searching?: remaining != [])}
  end

  def handle_info({:command_palette_search_timeout, _seq, _provider_index, _pid}, socket) do
    {:noreply, socket}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, socket) do
    {matched, remaining} = Enum.split_with(socket.assigns.search_tasks, &(&1.ref == ref))

    Enum.each(matched, fn handle ->
      Process.cancel_timer(handle.timer)

      if reason not in [:normal, :shutdown, :killed] do
        Logger.warning(
          "command_palette: #{inspect(handle.provider)}.search/2 exited: #{inspect(reason)}"
        )
      end
    end)

    {:noreply, assign(socket, search_tasks: remaining, searching?: remaining != [])}
  end

  def handle_info({:command_palette_action_result, result}, socket) do
    socket =
      case result do
        :ok ->
          socket

        {:ok, message} ->
          put_flash(socket, :info, message)

        {:error, message} ->
          put_flash(socket, :error, message)

        {:navigate, path} ->
          navigate_to(socket, path, socket.assigns.has_live_view?)
      end

    {:noreply, socket}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div
      id="command-palette-root"
      phx-hook=".CommandPalette"
      data-open={to_string(@open?)}
    >
      <div id="command-palette-flashes" aria-live="polite">
        <.flash id="command-palette-flash-info" kind={:info} flash={@flash} />
        <.flash id="command-palette-flash-error" kind={:error} flash={@flash} />
      </div>

      <div
        :if={@open?}
        id="command-palette-dialog"
        class="modal-terminal items-start pt-[12vh]"
        role="dialog"
        aria-modal="true"
        aria-label="Command palette"
      >
        <div
          id="command-palette-backdrop"
          class="modal-backdrop-blur"
          aria-hidden="true"
          phx-click="close"
        >
        </div>

        <.focus_wrap id="command-palette-panel" class="modal-panel max-w-xl overflow-hidden">
          <div class="command-palette-header">
            <.icon
              name="hero-magnifying-glass"
              class="command-palette-search-icon size-[1.125rem]"
            />
            <input
              id="command-palette-input"
              type="text"
              role="combobox"
              aria-expanded="true"
              aria-controls="command-palette-listbox"
              aria-autocomplete="list"
              aria-label="Search commands"
              placeholder="Type a command or search..."
              autocomplete="off"
              spellcheck="false"
              class="command-palette-input"
            />
            <.spinner :if={@searching?} class="size-4 shrink-0 text-muted" />
            <button
              id="command-palette-close"
              type="button"
              class="modal-close-btn"
              aria-label="Close command palette"
              phx-click="close"
            >
              ESC
            </button>
          </div>

          <div
            id="command-palette-listbox"
            role="listbox"
            aria-label="Commands"
            class="max-h-80 overflow-y-auto py-2.5"
          >
            <div
              :if={@groups == [] and not @searching?}
              id="command-palette-empty"
              class="px-4 py-8 text-center text-sm text-muted"
            >
              No matching commands.
            </div>

            <div :for={{heading, entries} <- @groups} class="px-2.5 pb-1.5 last:pb-0">
              <div
                role="presentation"
                class="px-2.5 py-1.5 font-mono text-[11px] font-semibold uppercase tracking-wider text-muted"
              >
                {heading}
              </div>

              <button
                :for={entry <- entries}
                id={"command-palette-option-#{entry.flat_index}"}
                type="button"
                role="option"
                aria-selected="false"
                data-palette-option
                data-command-id={entry.key}
                phx-click="select"
                phx-value-id={entry.key}
                class="flex w-full items-center gap-2.5 rounded-sm px-2.5 py-2 text-left text-sm text-base-content transition-colors hover:bg-base-200 focus-visible:outline-2 focus-visible:outline-primary"
              >
                <.icon
                  :if={entry.command.icon}
                  name={entry.command.icon}
                  class="size-4 shrink-0 text-muted"
                />
                <span class="min-w-0 flex-1 truncate font-medium">
                  {entry.command.title}
                </span>
                <span
                  :if={entry.command.subtitle}
                  class="max-w-48 shrink-0 truncate font-mono text-xs text-muted"
                >
                  {entry.command.subtitle}
                </span>
              </button>
            </div>
          </div>

          <div class="flex items-center justify-between border-t border-base-300 bg-base-200 px-4 py-2 font-mono text-[11px] text-muted">
            <span>↑↓ navigate · ↵ select · esc close</span>
            <span data-palette-shortcut-hint>⌘K</span>
          </div>
        </.focus_wrap>
      </div>
    </div>

    <script :type={Phoenix.LiveView.ColocatedHook} name=".CommandPalette">
      const isMac = () => {
        const platform =
          (navigator.userAgentData && navigator.userAgentData.platform) ||
          navigator.platform ||
          "";
        return /mac|iphone|ipad|ipod/i.test(platform);
      };

      const shortcutLabel = () => (isMac() ? "⌘K" : "Ctrl K");

      export default {
        mounted() {
          this.isOpen = this.el.dataset.open === "true";
          this.activeIndex = 0;
          this.opener = null;
          this.debounceTimer = null;

          this.syncShortcutHints();

          this.onKeydown = (e) => {
            if ((e.metaKey || e.ctrlKey) && !e.altKey && e.key.toLowerCase() === "k") {
              if (e.repeat) return;
              e.preventDefault();
              if (this.isOpen) {
                this.closePalette();
              } else {
                this.openPalette();
              }
              return;
            }

            if (!this.isOpen) return;

            if (e.key === "Escape") {
              e.preventDefault();
              this.closePalette();
            } else if (e.key === "ArrowDown") {
              e.preventDefault();
              this.moveHighlight(1);
            } else if (e.key === "ArrowUp") {
              e.preventDefault();
              this.moveHighlight(-1);
            } else if (e.key === "Enter") {
              const active = this.options()[this.activeIndex];
              if (active) {
                e.preventDefault();
                this.pushEvent("select", { id: active.dataset.commandId });
              }
            }
          };

          this.onOpenEvent = () => {
            if (!this.isOpen) this.openPalette();
          };

          this.onInput = (e) => {
            if (!this.isOpen || e.target.id !== "command-palette-input") return;
            const query = e.target.value;
            clearTimeout(this.debounceTimer);
            this.debounceTimer = setTimeout(() => {
              if (this.isOpen) {
                this.pushEvent("search", { query });
              }
            }, 150);
          };

          this.onMouseMove = (e) => {
            if (!this.isOpen) return;
            const option = e.target.closest("[data-palette-option]");
            if (!option) return;
            const idx = this.options().indexOf(option);
            if (idx !== -1 && idx !== this.activeIndex) {
              this.activeIndex = idx;
              this.applyHighlight(false);
            }
          };

          this.onNavigate = () => this.syncShortcutHints();

          window.addEventListener("keydown", this.onKeydown);
          window.addEventListener("phx:open-command-palette", this.onOpenEvent);
          window.addEventListener("phx:page-loading-stop", this.onNavigate);
          this.el.addEventListener("input", this.onInput);
          this.el.addEventListener("mousemove", this.onMouseMove);

          this.handleEvent("command-palette:visit", ({ href, method }) => {
            this.visitHref(href, method || "get");
          });
        },

        updated() {
          const nowOpen = this.el.dataset.open === "true";
          const wasOpen = this.isOpen;
          this.isOpen = nowOpen;

          this.syncShortcutHints();

          if (nowOpen && !wasOpen) {
            this.activeIndex = 0;
            const input = this.el.querySelector("#command-palette-input");
            if (input) {
              input.value = "";
              requestAnimationFrame(() => input.focus());
            }
            this.applyHighlight(false);
          } else if (nowOpen) {
            const opts = this.options();
            if (this.activeIndex >= opts.length) {
              this.activeIndex = Math.max(opts.length - 1, 0);
            }
            this.applyHighlight(false);
          } else if (!nowOpen && wasOpen) {
            clearTimeout(this.debounceTimer);
            if (this.opener && this.opener.isConnected) {
              const target = this.opener;
              this.opener = null;
              requestAnimationFrame(() => target.focus());
            } else {
              this.opener = null;
            }
          }
        },

        destroyed() {
          clearTimeout(this.debounceTimer);
          window.removeEventListener("keydown", this.onKeydown);
          window.removeEventListener("phx:open-command-palette", this.onOpenEvent);
          window.removeEventListener("phx:page-loading-stop", this.onNavigate);
          this.el.removeEventListener("input", this.onInput);
          this.el.removeEventListener("mousemove", this.onMouseMove);
        },

        openPalette() {
          this.opener = document.activeElement;
          const accountEl = document.querySelector("[data-palette-account]");
          const accountSlug = accountEl ? accountEl.dataset.paletteAccount || null : null;
          const hasLiveView = Array.from(document.querySelectorAll("[data-phx-main]")).some(
            (el) => !el.contains(this.el)
          );
          this.pushEvent("open", {
            account_slug: accountSlug,
            has_live_view: hasLiveView,
          });
        },

        closePalette() {
          clearTimeout(this.debounceTimer);
          this.pushEvent("close", {});
        },

        options() {
          return Array.from(this.el.querySelectorAll("[data-palette-option]"));
        },

        moveHighlight(delta) {
          const opts = this.options();
          if (opts.length === 0) return;
          this.activeIndex = (this.activeIndex + delta + opts.length) % opts.length;
          this.applyHighlight(true);
        },

        applyHighlight(scroll) {
          const opts = this.options();
          const input = this.el.querySelector("#command-palette-input");

          opts.forEach((opt, idx) => {
            const selected = idx === this.activeIndex;
            opt.setAttribute("aria-selected", selected ? "true" : "false");
            opt.classList.toggle("bg-primary/10", selected);
            opt.classList.toggle("text-primary", selected);
          });

          const active = opts[this.activeIndex];
          if (input) {
            if (active && active.id) {
              input.setAttribute("aria-activedescendant", active.id);
            } else {
              input.removeAttribute("aria-activedescendant");
            }
          }

          if (scroll && active) {
            active.scrollIntoView({ block: "nearest" });
          }
        },

        syncShortcutHints() {
          const label = shortcutLabel();
          document
            .querySelectorAll("[data-palette-shortcut], [data-palette-shortcut-hint]")
            .forEach((el) => {
              el.textContent = label;
            });
        },

        visitHref(href, method) {
          const verb = String(method || "get").toLowerCase();
          if (verb === "get") {
            window.location.assign(href);
            return;
          }

          const csrf = document
            .querySelector("meta[name='csrf-token']")
            ?.getAttribute("content");

          const form = document.createElement("form");
          form.method = "post";
          form.action = href;
          form.style.display = "none";

          if (csrf) {
            const csrfInput = document.createElement("input");
            csrfInput.type = "hidden";
            csrfInput.name = "_csrf_token";
            csrfInput.value = csrf;
            form.appendChild(csrfInput);
          }

          if (verb !== "post") {
            const methodInput = document.createElement("input");
            methodInput.type = "hidden";
            methodInput.name = "_method";
            methodInput.value = verb;
            form.appendChild(methodInput);
          }

          document.body.appendChild(form);
          form.submit();
        },
      };
    </script>
    """
  end

  defp close_palette(socket) do
    CommandPalette.cancel_searches(socket.assigns.search_tasks)

    assign(socket,
      open?: false,
      query: "",
      search_results: %{},
      search_tasks: [],
      groups: [],
      entries_by_key: %{},
      searching?: false
    )
  end

  defp rebuild_view(socket) do
    filtered = CommandPalette.filter_commands(socket.assigns.commands, socket.assigns.query)

    ordered_search =
      socket.assigns.search_results
      |> Enum.sort_by(fn {provider_index, _entries} -> provider_index end)
      |> Enum.flat_map(fn {_provider_index, entries} -> entries end)

    {groups, _next_index} =
      filtered
      |> CommandPalette.group_entries(ordered_search)
      |> Enum.map_reduce(0, fn {heading, entries}, start_index ->
        indexed =
          entries
          |> Enum.with_index(start_index)
          |> Enum.map(fn {entry, flat_index} -> Map.put(entry, :flat_index, flat_index) end)

        {{heading, indexed}, start_index + length(indexed)}
      end)

    entries_by_key =
      for {_heading, entries} <- groups,
          entry <- entries,
          into: %{},
          do: {entry.key, entry.command}

    assign(socket, groups: groups, entries_by_key: entries_by_key)
  end

  defp execute_command(socket, %Command{js_event: event, js_detail: detail}, _context, _live?)
       when is_binary(event), do: push_event(socket, event, detail)

  defp execute_command(socket, %Command{navigate: path}, _context, has_live_view?)
       when is_binary(path) do
    navigate_to(socket, path, has_live_view?)
  end

  defp execute_command(socket, %Command{href: path, method: method}, _context, _has_live_view?)
       when is_binary(path) do
    push_event(socket, "command-palette:visit", %{
      href: path,
      method: Atom.to_string(method || :get)
    })
  end

  defp execute_command(socket, %Command{run: fun} = command, context, _has_live_view?)
       when is_function(fun, 1) do
    {:ok, _pid} = CommandPalette.run_action(command, context, self())
    socket
  end

  defp navigate_to(socket, path, true), do: push_navigate(socket, to: path)
  defp navigate_to(socket, path, false), do: redirect(socket, to: path)

  defp finish_search_handle(%{ref: ref, timer: timer}) do
    Process.cancel_timer(timer)
    Process.demonitor(ref, [:flush])
    :ok
  end

  defp refresh_session_scope(%{assigns: %{user_token: token}}) when is_binary(token) do
    case Accounts.get_user_by_session_token(token) do
      {user, _inserted_at} ->
        row = Impersonation.open_for_session(token)
        scope = Scope.for_user(user)

        effective_scope =
          case Impersonating.apply_installation(scope, row) do
            {:ok, impersonating} -> impersonating
            _ended_or_not_applied -> scope
          end

        {effective_scope, row}

      nil ->
        {nil, nil}
    end
  end

  defp refresh_session_scope(socket) do
    {socket.assigns[:current_scope], socket.assigns[:impersonation]}
  end

  defp resolve_account_scope(scope, impersonation_row, slug) when is_binary(slug) do
    base_user = Impersonating.base_scope(scope).user

    with {:ok, account} <- AccountContext.get_account_for_user_by_slug(base_user, slug),
         {:ok, loaded_scope, _ended} <-
           Impersonating.load_account(scope, impersonation_row, account) do
      {loaded_scope, account}
    else
      _other -> {scope, nil}
    end
  end

  defp resolve_account_scope(scope, _impersonation_row, _slug), do: {scope, nil}

  defp normalize_slug(slug) when is_binary(slug) do
    trimmed = String.trim(slug)
    if trimmed == "", do: nil, else: trimmed
  end

  defp normalize_slug(_other), do: nil
end

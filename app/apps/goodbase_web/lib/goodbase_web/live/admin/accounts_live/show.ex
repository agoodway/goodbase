defmodule GoodBaseWeb.Admin.AccountsLive.Show do
  @moduledoc """
  Superadmin configuration screen for a single account (`/admin/accounts/:id`),
  arranged as a two-pane console (`?section=...`).

  Ships with three built-in sections:

    * `permissions` - sets whether the account uses all catalog permissions
      (`:all`) or an explicit allowlist (`:custom`). In `:custom` mode, newly
      added catalog permissions stay disabled until enabled here, and existing
      `role_permissions` rows outside the allowlist are kept and soft-masked.
    * `feature_flags` - configures per-account overrides (inherit, force on, or
      force off) for every installation feature flag (`GoodBase.FeatureFlags`).
    * `status` - inspects account metadata and suspends or reactivates the
      account (`GoodBase.Accounts.update_account_status/3`).

  ## User-app sections

  A user app can register extra configuration sections on this page via
  `config :goodbase_web, :admin_account_sections`, a keyword list where each
  entry names a label and either a `Phoenix.LiveComponent` module or a
  1-arity `{Module, :function}` component:

      config :goodbase_web, :admin_account_sections,
        billing: [label: "Billing", component: MyAppWeb.Admin.AccountBillingComponent],
        summary: [label: "Summary", component: {MyAppWeb.Admin.AccountSummary, :panel}]

  Each component receives `account` (`%GoodBase.Accounts.Account{}`) and
  `current_scope` (`%GoodBase.Accounts.Scope{}`). A LiveComponent may send
  `{:account_section_flash, :info | :error, message}` or `:account_updated` to
  `self()` to show a flash message or reload the account summary. Keyword config
  merges by key; `key: false` removes an entry, and invalid or colliding entries
  are skipped.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Accounts
  alias GoodBase.Authorization
  alias GoodBase.Authorization.Catalog
  alias GoodBase.FeatureFlags
  alias GoodBase.FeatureFlags.Rollout

  @builtin_section_keys ["permissions", "feature_flags", "status"]

  @flag_override_options [
    {:inherit, "inherit", "Inherit"},
    {:allow, "allow", "On"},
    {:deny, "deny", "Off"}
  ]

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    case load_account_data(id) do
      {:ok, data} ->
        if connected?(socket), do: Authorization.subscribe(data.account.id)

        {:ok,
         socket
         |> assign(
           page_title: data.account.name,
           active_section: "permissions",
           sections: sections(),
           confirm_suspend?: false
         )
         |> assign_account_data(data, reset_draft: true)}

      {:error, :not_found} ->
        raise GoodBaseWeb.NotFoundError
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    section_list = sections()

    {:noreply,
     assign(socket,
       sections: section_list,
       active_section: resolve_section(params["section"], section_list)
     )}
  end

  @impl true
  def handle_info(
        {:permissions_changed, account_id},
        %{assigns: %{account: %{id: account_id}}} = socket
      ) do
    case load_account_data(account_id) do
      {:ok, data} ->
        {:noreply, assign_account_data(socket, data, reset_draft: not dirty?(socket.assigns))}

      {:error, :not_found} ->
        {:noreply, account_gone(socket)}
    end
  end

  def handle_info({event, kind, message}, socket)
      when event in [:account_section_flash, :section_flash] and kind in [:info, :error] and
             is_binary(message) do
    {:noreply, put_flash(socket, kind, message)}
  end

  def handle_info(event, socket) when event in [:account_updated, :record_updated] do
    case load_account_data(socket.assigns.account.id) do
      {:ok, data} ->
        {:noreply,
         socket
         |> assign(page_title: data.account.name)
         |> assign_account_data(data, reset_draft: not dirty?(socket.assigns))}

      {:error, :not_found} ->
        {:noreply, account_gone(socket)}
    end
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl true
  def handle_event("change_permissions", %{"permissions" => %{} = params}, socket) do
    next_mode = parse_mode(params["mode"], socket.assigns.draft_mode)
    prev_mode = socket.assigns.draft_mode

    next_permissions =
      cond do
        next_mode == :all ->
          socket.assigns.draft_permissions

        prev_mode == :all and next_mode == :custom ->
          if socket.assigns.saved_mode == :custom,
            do: socket.assigns.saved_permissions,
            else: Catalog.names()

        true ->
          parse_allowed(params["allowed"])
      end

    {:noreply,
     assign(socket,
       draft_mode: next_mode,
       draft_permissions: next_permissions
     )}
  end

  def handle_event(
        "toggle_feature",
        %{"feature" => feature_key},
        %{assigns: %{draft_mode: :custom}} = socket
      )
      when is_binary(feature_key) do
    case find_feature_permissions(socket.assigns.groups, feature_key) do
      nil ->
        {:noreply, socket}

      perms ->
        updated = toggle_feature_permissions(socket.assigns.draft_permissions, perms)
        {:noreply, assign(socket, :draft_permissions, updated)}
    end
  end

  def handle_event("toggle_feature", _params, socket), do: {:noreply, socket}

  def handle_event("select_all_permissions", _params, socket) do
    if socket.assigns.draft_mode == :custom do
      {:noreply, assign(socket, :draft_permissions, Catalog.names())}
    else
      {:noreply, socket}
    end
  end

  def handle_event("clear_all_permissions", _params, socket) do
    if socket.assigns.draft_mode == :custom do
      {:noreply, assign(socket, :draft_permissions, MapSet.new())}
    else
      {:noreply, socket}
    end
  end

  def handle_event("discard_permissions", _params, socket) do
    {:noreply,
     socket
     |> assign(
       draft_mode: socket.assigns.saved_mode,
       draft_permissions: socket.assigns.saved_permissions
     )
     |> clear_flash(:error)}
  end

  def handle_event("save_permissions", _params, socket) do
    %{
      current_scope: scope,
      account: account,
      draft_mode: mode,
      draft_permissions: permissions
    } = socket.assigns

    with {:ok, _updated} <-
           Authorization.update_account_permissions(
             scope,
             account.id,
             mode,
             MapSet.to_list(permissions)
           ),
         {:ok, data} <- load_account_data(account.id) do
      {:noreply,
       socket
       |> assign_account_data(data, reset_draft: true)
       |> clear_flash(:error)
       |> put_flash(:info, "Account permissions saved.")}
    else
      {:error, :not_found} ->
        {:noreply, account_gone(socket)}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not save account permissions.")}
    end
  end

  def handle_event("set_account_flag", %{"flag-id" => flag_id, "state" => state}, socket)
      when is_binary(flag_id) and state in ["inherit", "allow", "deny"] do
    account = socket.assigns.account
    override = parse_flag_override(state)

    case FeatureFlags.set_account_flag(socket.assigns.current_scope, flag_id, account, override) do
      {:ok, flag} ->
        message = flag_override_flash(flag.name, account.name, override)

        {:noreply,
         socket
         |> assign(:flag_rows, FeatureFlags.list_flags_for_account(account.id))
         |> clear_flash(:error)
         |> put_flash(:info, message)}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, "You are not authorized to change feature flags.")}

      {:error, :not_found} ->
        {:noreply,
         socket
         |> assign(:flag_rows, FeatureFlags.list_flags_for_account(account.id))
         |> put_flash(:error, "Flag not found.")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not update feature flag.")}
    end
  end

  def handle_event("ask_suspend_account", _params, socket) do
    {:noreply, assign(socket, :confirm_suspend?, true)}
  end

  def handle_event("cancel_suspend_account", _params, socket) do
    {:noreply, assign(socket, :confirm_suspend?, false)}
  end

  def handle_event("suspend_account", _params, socket) do
    socket = assign(socket, :confirm_suspend?, false)
    update_status(socket, :suspended, "Account suspended.")
  end

  def handle_event("reactivate_account", _params, socket) do
    update_status(socket, :active, "Account reactivated.")
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp load_account_data(id) do
    with {:ok, summary} <- Accounts.get_account_admin(id),
         {:ok, perm_config} <- Authorization.account_permission_config(summary.account.id) do
      {:ok,
       Map.merge(summary, %{
         perm_config: perm_config,
         groups: Catalog.grouped(),
         catalog_count: MapSet.size(Catalog.names()),
         role_counts: Authorization.role_permission_counts(summary.account.id),
         flag_rows: FeatureFlags.list_flags_for_account(summary.account.id)
       })}
    end
  end

  defp assign_account_data(socket, data, opts) do
    socket =
      assign(socket,
        account: data.account,
        member_count: data.member_count,
        role_count: data.role_count,
        saved_mode: data.perm_config.mode,
        saved_permissions: data.perm_config.permissions,
        groups: data.groups,
        catalog_count: data.catalog_count,
        role_counts: data.role_counts,
        flag_rows: data.flag_rows
      )

    if Keyword.get(opts, :reset_draft, false) do
      assign(socket,
        draft_mode: data.perm_config.mode,
        draft_permissions: data.perm_config.permissions
      )
    else
      socket
    end
  end

  defp update_status(socket, status, success_message) do
    account = socket.assigns.account

    with {:ok, _updated} <-
           Accounts.update_account_status(socket.assigns.current_scope, account.id, status),
         {:ok, data} <- load_account_data(account.id) do
      focus_target =
        if status == :suspended, do: "reactivate-account", else: "ask-suspend-account"

      {:noreply,
       socket
       |> assign_account_data(data, reset_draft: false)
       |> clear_flash(:error)
       |> put_flash(:info, success_message)
       |> push_event("focus_status_action", %{id: focus_target})}
    else
      {:error, :not_found} ->
        {:noreply, account_gone(socket)}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not update account status.")}
    end
  end

  defp find_feature_permissions(groups, feature_key) do
    case Enum.find(groups, fn {feature, _perms} -> feature.key() == feature_key end) do
      {_feature, perms} -> perms
      nil -> nil
    end
  end

  defp toggle_feature_permissions(current, perms) do
    names = MapSet.new(perms, & &1.name)

    if MapSet.subset?(names, current),
      do: MapSet.difference(current, names),
      else: MapSet.union(current, names)
  end

  defp account_gone(socket) do
    socket
    |> put_flash(:error, "Account not found.")
    |> push_navigate(to: ~p"/admin/accounts")
  end

  defp parse_mode("all", _fallback), do: :all
  defp parse_mode("custom", _fallback), do: :custom
  defp parse_mode(_other, fallback), do: fallback

  defp parse_allowed(list) when is_list(list) do
    catalog = Catalog.names()

    list
    |> Enum.filter(&(is_binary(&1) and MapSet.member?(catalog, &1)))
    |> MapSet.new()
  end

  defp parse_allowed(_other), do: MapSet.new()

  defp dirty?(%{
         draft_mode: mode,
         saved_mode: mode,
         draft_permissions: draft,
         saved_permissions: saved
       }) do
    mode == :custom and not MapSet.equal?(draft, saved)
  end

  defp dirty?(%{draft_mode: _, saved_mode: _}), do: true

  defp resolve_section(key, section_list) when is_binary(key) do
    if Enum.any?(section_list, &(&1.key == key)), do: key, else: "permissions"
  end

  defp resolve_section(_other, _section_list), do: "permissions"

  defp sections do
    builtin = [
      %{key: "permissions", label: "Permissions", kind: :builtin},
      %{key: "feature_flags", label: "Feature flags", kind: :builtin},
      %{key: "status", label: "Status", kind: :builtin}
    ]

    builtin ++
      GoodBaseWeb.SettingsSections.load(:admin_account_sections, nil, @builtin_section_keys)
  end

  defp section_path(account, "permissions"), do: ~p"/admin/accounts/#{account.id}"
  defp section_path(account, key), do: ~p"/admin/accounts/#{account.id}?section=#{key}"

  defp status_label(:active), do: "Active"
  defp status_label(:suspended), do: "Suspended"

  defp rail_note("permissions"),
    do:
      "Custom allowlists cap every role in the account, including Owner, and keep newly added catalog permissions off until enabled."

  defp rail_note("feature_flags"),
    do:
      "Per-account overrides take effect immediately for this account without changing global defaults."

  defp rail_note("status"),
    do:
      "Suspending an account takes effect immediately and is audited; reactivating restores everything."

  defp rail_note(_other), do: nil

  defp parse_flag_override("allow"), do: :allow
  defp parse_flag_override("deny"), do: :deny
  defp parse_flag_override("inherit"), do: :inherit

  defp flag_override_flash(flag_name, account_name, :allow),
    do: "#{flag_name} forced on for #{account_name}."

  defp flag_override_flash(flag_name, account_name, :deny),
    do: "#{flag_name} forced off for #{account_name}."

  defp flag_override_flash(flag_name, account_name, :inherit),
    do: "#{flag_name} reset to inherit global state for #{account_name}."

  defp flag_reason_label({:account_override, true}), do: "Forced on"
  defp flag_reason_label({:account_override, false}), do: "Forced off"
  defp flag_reason_label({:user_override, true}), do: "Forced on (user)"
  defp flag_reason_label({:user_override, false}), do: "Forced off (user)"
  defp flag_reason_label({:group, key, true}), do: "Group: #{key}"
  defp flag_reason_label({:group, key, false}), do: "Denied by group: #{key}"
  defp flag_reason_label(:global), do: "On globally"

  defp flag_reason_label({:rollout, :accounts, bp, score: _score}),
    do: "#{Rollout.format_percentage(bp)} rollout"

  defp flag_reason_label({:rollout_excluded, :accounts, bp, score: score}),
    do: "#{Rollout.format_percentage(bp)} rollout (score #{Rollout.format_score(score)})"

  defp flag_reason_label({:rollout, :users, bp, score: _score}),
    do: "#{Rollout.format_percentage(bp)} of users"

  defp flag_reason_label({:rollout_excluded, :users, bp, score: _score}),
    do: "#{Rollout.format_percentage(bp)} of users"

  defp flag_reason_label({:rollout, :time, bp}),
    do: "#{Rollout.format_percentage(bp)} of time"

  defp flag_reason_label({:rollout_excluded, :time, bp}),
    do: "#{Rollout.format_percentage(bp)} of time"

  defp flag_reason_label(:default), do: "Off globally"
  defp flag_reason_label(:missing), do: "Missing"

  defp permission_dom_id(name), do: "account-permission-" <> String.replace(name, ":", "-")

  defp feature_selected_count(permissions, selected) do
    Enum.count(permissions, &MapSet.member?(selected, &1.name))
  end

  defp feature_all_selected?(permissions, selected) do
    Enum.all?(permissions, &MapSet.member?(selected, &1.name))
  end

  defp count_label(1, singular), do: "1 #{singular}"
  defp count_label(n, singular), do: "#{n} #{singular}s"

  defp masked_role_grant_count(draft_mode, draft_permissions, role_counts) do
    if draft_mode == :custom do
      Enum.count(role_counts, fn {perm, count} ->
        count > 0 and not MapSet.member?(draft_permissions, perm)
      end)
    else
      0
    end
  end

  @impl true
  def render(assigns) do
    dirty = dirty?(assigns)
    active_obj = Enum.find(assigns.sections, &(&1.key == assigns.active_section))

    masked_count =
      masked_role_grant_count(
        assigns.draft_mode,
        assigns.draft_permissions,
        assigns.role_counts
      )

    effective_flags_count = Enum.count(assigns.flag_rows, & &1.effective?)

    assigns =
      assign(assigns,
        dirty?: dirty,
        active_section_obj: active_obj,
        masked_grant_count: masked_count,
        effective_flags_count: effective_flags_count
      )

    ~H"""
    <Layouts.admin
      flash={@flash}
      current_scope={@current_scope}
      title={@account.name}
      active={:accounts}
    >
      <:actions>
        <.button
          navigate={~p"/admin/account-profiles?account_id=#{@account.id}"}
          size="sm"
        >
          Account profile
        </.button>
        <.button
          id="admin-account-back"
          navigate={~p"/admin/accounts"}
          variant="ghost"
          size="sm"
          icon="hero-arrow-left-mini"
        >
          All accounts
        </.button>
      </:actions>

      <div id="admin-account-meta" class="flex flex-wrap items-center gap-x-4 gap-y-2 text-xs">
        <span class="inline-flex items-center gap-2">
          <.tag id="admin-account-slug">{@account.slug}</.tag>
          <.status_badge
            id="admin-account-status"
            kind={if(@account.status == :active, do: "primary", else: "error")}
          >
            {status_label(@account.status)}
          </.status_badge>
        </span>
        <span class="font-mono text-muted tabular-nums">
          {count_label(@member_count, "member")}
        </span>
        <span class="font-mono text-muted tabular-nums">
          {count_label(@role_count, "role")}
        </span>
        <span class="font-mono text-muted tabular-nums">
          Created {Calendar.strftime(@account.inserted_at, "%Y-%m-%d %H:%M")} UTC
        </span>
      </div>

      <div class="settings-shell">
        <aside class="settings-rail" aria-label="Account sections">
          <nav aria-label="Account configuration sections">
            <div class="nav-section-header hidden lg:block">// Sections</div>
            <div class="settings-source-list">
              <.link
                :for={section <- @sections}
                id={"account-section-nav-#{section.key}"}
                patch={section_path(@account, section.key)}
                aria-current={section.key == @active_section && "page"}
                class={[
                  "nav-item settings-source-link",
                  section.key == @active_section && "active"
                ]}
              >
                <span class="truncate">{section.label}</span>
                <span
                  :if={section.key == "permissions"}
                  class="flex shrink-0 items-center font-mono text-[11px] tabular-nums"
                >
                  <span :if={@saved_mode == :custom} class="text-primary">
                    {MapSet.size(@saved_permissions)}/{@catalog_count}
                  </span>
                  <span :if={@saved_mode == :all} class="text-muted">All</span>
                </span>
                <span
                  :if={section.key == "feature_flags"}
                  class="flex shrink-0 items-center font-mono text-[11px] tabular-nums"
                >
                  <span :if={@effective_flags_count > 0} class="text-primary">
                    {@effective_flags_count}/{length(@flag_rows)}
                  </span>
                  <span :if={@effective_flags_count == 0 and @flag_rows != []} class="text-muted">
                    0/{length(@flag_rows)}
                  </span>
                  <span :if={@flag_rows == []} class="text-muted">
                    0
                  </span>
                </span>
                <span
                  :if={section.key == "status"}
                  class="flex shrink-0 items-center font-mono text-[11px]"
                >
                  <span :if={@account.status == :suspended} class="text-error">Suspended</span>
                  <span :if={@account.status == :active} class="text-muted">Active</span>
                </span>
              </.link>
            </div>
          </nav>

          <p :if={rail_note(@active_section)} class="settings-rail-note hidden lg:block">
            {rail_note(@active_section)}
          </p>
        </aside>

        <div class="min-w-0 space-y-4">
          <%= case @active_section_obj do %>
            <% %{kind: :builtin, key: "permissions"} -> %>
              <.permissions_section
                groups={@groups}
                catalog_count={@catalog_count}
                role_counts={@role_counts}
                saved_mode={@saved_mode}
                draft_mode={@draft_mode}
                draft_permissions={@draft_permissions}
                dirty?={@dirty?}
                masked_grant_count={@masked_grant_count}
              />
            <% %{kind: :builtin, key: "feature_flags"} -> %>
              <.feature_flags_section account={@account} flag_rows={@flag_rows} />
            <% %{kind: :builtin, key: "status"} -> %>
              <.status_section
                account={@account}
                member_count={@member_count}
                role_count={@role_count}
              />
            <% section -> %>
              <GoodBaseWeb.SettingsSections.section
                section={section}
                id={"admin-account-section-#{section.key}-#{@account.id}"}
                data={%{account: @account, current_scope: @current_scope}}
              />
          <% end %>
        </div>
      </div>

      <.confirm_dialog
        :if={@confirm_suspend?}
        id="confirm-suspend-account"
        title="Suspend account"
        confirm_label="Suspend account"
        on_confirm="suspend_account"
        on_cancel="cancel_suspend_account"
      >
        Suspend <strong>{@account.name}</strong>? Members will immediately lose access to its
        dashboard, API keys and OAuth clients will stop working, and its MCP endpoint will return
        404. No data will be deleted and you can reactivate the account at any time.
      </.confirm_dialog>
    </Layouts.admin>
    """
  end

  attr :groups, :list, required: true
  attr :catalog_count, :integer, required: true
  attr :role_counts, :map, required: true
  attr :saved_mode, :atom, required: true
  attr :draft_mode, :atom, required: true
  attr :draft_permissions, :any, required: true
  attr :dirty?, :boolean, required: true
  attr :masked_grant_count, :integer, required: true

  defp permissions_section(assigns) do
    ~H"""
    <.panel id="account-permissions-panel" title="Permissions" class="settings-panel">
      <:actions>
        <div
          aria-live="polite"
          aria-atomic="true"
          class="flex items-center gap-2 font-mono text-[11px] normal-case tracking-normal text-muted"
        >
          <span :if={@draft_mode == :all} id="permissions-summary">
            All {@catalog_count} permissions
          </span>
          <span :if={@draft_mode == :custom} id="permissions-summary" class="text-primary">
            {MapSet.size(@draft_permissions)} of {@catalog_count} enabled
          </span>
        </div>
      </:actions>

      <p class="settings-panel-lead">
        Control which catalog permissions this account can grant in its roles. Disallowing a
        permission masks it everywhere immediately without deleting existing role grants, so
        re-enabling it later restores roles intact.
      </p>

      <form
        id="account-permissions-form"
        phx-change="change_permissions"
        phx-submit="save_permissions"
      >
        <div class="p-4">
          <.choice_group
            id="account-permission-mode"
            type="radio"
            legend="Access mode"
            name="permissions[mode]"
            selected={Atom.to_string(@draft_mode)}
            options={[
              %{
                id: "account-permission-mode-all",
                value: "all",
                label: "All catalog permissions",
                description:
                  "Roles can use every permission in the catalog, including new permissions added in future releases."
              },
              %{
                id: "account-permission-mode-custom",
                value: "custom",
                label: "Custom allowlist",
                description:
                  "Roles can only use the permissions selected below. Permissions added to the catalog later stay off until enabled here."
              }
            ]}
          />

          <.notice
            :if={@draft_mode == :custom and MapSet.size(@draft_permissions) == 0}
            id="permissions-empty-warning"
            kind="warning"
            role="status"
            class="mt-3"
          >
            No permissions are enabled. Members in this account, including owners, will not be able
            to perform any permission-gated actions until at least one permission is enabled.
          </.notice>

          <.notice
            :if={@masked_grant_count > 0}
            id="permissions-masked-notice"
            kind="info"
            role="status"
            class="mt-3"
          >
            {count_label(@masked_grant_count, "disabled permission")}
            {if @masked_grant_count == 1, do: "is", else: "are"} currently granted on existing
            roles in this account. Those grants will be masked until re-enabled.
          </.notice>
        </div>

        <div :if={@draft_mode == :custom} id="account-permissions-allowlist">
          <input type="hidden" name="permissions[allowed][]" value="" />

          <div class="flex flex-wrap items-center justify-between gap-2 border-t border-[var(--line)] px-4 py-2">
            <span class="font-mono text-[11px] uppercase tracking-wider text-muted">
              Allowed permissions
            </span>
            <div class="flex items-center gap-1">
              <.button
                id="permissions-select-all"
                type="button"
                variant="ghost"
                size="sm"
                phx-click="select_all_permissions"
              >
                Enable all
              </.button>
              <.button
                id="permissions-clear-all"
                type="button"
                variant="ghost"
                size="sm"
                phx-click="clear_all_permissions"
              >
                Disable all
              </.button>
            </div>
          </div>

          <div
            :for={{feature, permissions} <- @groups}
            id={"account-permissions-feature-#{feature.key()}"}
            role="group"
            aria-labelledby={"account-permissions-feature-heading-#{feature.key()}"}
            class="border-t border-[var(--line)]"
          >
            <div class="flex flex-wrap items-center justify-between gap-3 border-b border-[var(--line-soft)] bg-base-200/60 px-4 py-2 font-mono text-[11px] font-semibold uppercase tracking-wider text-muted">
              <h3 id={"account-permissions-feature-heading-#{feature.key()}"}>
                <span aria-hidden="true">// </span>{feature.name()}
              </h3>
              <span class="flex items-center gap-3 font-mono text-[11px] normal-case tracking-normal tabular-nums">
                <span>
                  {feature_selected_count(permissions, @draft_permissions)}/{length(permissions)}
                </span>
                <.button
                  id={"toggle-feature-#{feature.key()}"}
                  type="button"
                  variant="ghost"
                  size="sm"
                  aria-label={
                    if feature_all_selected?(permissions, @draft_permissions),
                      do: "Disable all #{feature.name()} permissions",
                      else: "Enable all #{feature.name()} permissions"
                  }
                  phx-click="toggle_feature"
                  phx-value-feature={feature.key()}
                >
                  {if feature_all_selected?(permissions, @draft_permissions),
                    do: "Disable group",
                    else: "Enable group"}
                </.button>
              </span>
            </div>

            <div class="divide-y divide-[var(--line-soft)]">
              <div
                :for={permission <- permissions}
                id={"account-permission-row-#{String.replace(permission.name, ":", "-")}"}
                class="flex flex-col gap-2 px-4 py-3 sm:flex-row sm:items-start sm:justify-between sm:gap-x-4"
              >
                <div class="min-w-0 flex-1">
                  <.check_option
                    id={permission_dom_id(permission.name)}
                    name="permissions[allowed][]"
                    value={permission.name}
                    checked={MapSet.member?(@draft_permissions, permission.name)}
                  >
                    {permission.description}
                    <:description>
                      <span class="break-all font-mono text-[11px]">{permission.name}</span>
                    </:description>
                  </.check_option>
                </div>

                <div class="flex shrink-0 items-center gap-2 pt-0.5">
                  <span
                    :if={Map.get(@role_counts, permission.name, 0) > 0}
                    class="font-mono text-[11px] text-muted tabular-nums"
                  >
                    {count_label(Map.get(@role_counts, permission.name, 0), "role")}
                  </span>
                  <.status_badge kind={
                    if(MapSet.member?(@draft_permissions, permission.name),
                      do: "primary",
                      else: "neutral"
                    )
                  }>
                    {if MapSet.member?(@draft_permissions, permission.name),
                      do: "Allowed",
                      else: "Blocked"}
                  </.status_badge>
                </div>
              </div>
            </div>
          </div>
        </div>

        <div class="settings-footer">
          <div class="flex min-w-0 items-center gap-2 text-xs">
            <%= if @dirty? do %>
              <span
                id="permissions-dirty-indicator"
                class="inline-flex items-center gap-1.5 font-mono text-primary"
              >
                <span class="size-1.5 rounded-full bg-primary" aria-hidden="true" /> Unsaved changes
              </span>
            <% else %>
              <span class="text-muted">Changes take effect immediately for open sessions.</span>
            <% end %>
          </div>

          <div class="flex shrink-0 items-center gap-2">
            <.button
              :if={@dirty?}
              id="discard-account-permissions"
              type="button"
              variant="ghost"
              size="sm"
              phx-click="discard_permissions"
            >
              Discard
            </.button>
            <.button
              id="save-account-permissions"
              variant="primary"
              size="sm"
              phx-disable-with="Saving..."
              disabled={not @dirty?}
            >
              Save permissions
            </.button>
          </div>
        </div>
      </form>
    </.panel>
    """
  end

  attr :account, :map, required: true
  attr :flag_rows, :list, required: true

  defp feature_flags_section(assigns) do
    assigns = assign(assigns, :override_options, @flag_override_options)

    ~H"""
    <.panel id="account-feature-flags-panel" title="Feature flags" class="settings-panel">
      <:actions>
        <.button
          id="manage-feature-flags-link"
          navigate={~p"/admin/feature-flags"}
          variant="ghost"
          size="sm"
        >
          Manage flags
        </.button>
      </:actions>

      <p class="settings-panel-lead">
        Override flags for this account. Force on enables a globally off flag; Force off disables a
        globally on flag.
      </p>

      <div :if={@flag_rows == []} class="p-6">
        <.empty_state
          id="account-feature-flags-empty"
          icon="hero-flag"
          title="No feature flags yet"
        >
          Create a flag to toggle it per account.
          <:actions>
            <.button navigate={~p"/admin/feature-flags"} variant="primary" size="sm">
              Go to feature flags
            </.button>
          </:actions>
        </.empty_state>
      </div>

      <div
        :if={@flag_rows != []}
        id="account-feature-flags-list"
        class="divide-y divide-[var(--line-soft)]"
      >
        <div
          :for={row <- @flag_rows}
          id={"account-flag-row-#{row.flag.id}"}
          class="flex flex-col gap-2 px-4 py-3 sm:flex-row sm:items-center sm:justify-between sm:gap-x-4"
        >
          <div class="min-w-0 flex-1">
            <div class="flex flex-wrap items-center gap-2">
              <.text_link
                id={"account-flag-link-#{row.flag.id}"}
                navigate={~p"/admin/feature-flags/#{row.flag.id}"}
                class="break-all font-mono text-sm font-medium"
              >
                {row.flag.name}
              </.text_link>
              <.status_badge
                id={"account-flag-effective-#{row.flag.id}"}
                kind={if(row.effective?, do: "primary", else: "neutral")}
              >
                {if row.effective?, do: "On", else: "Off"}
              </.status_badge>
              <span
                id={"account-flag-reason-#{row.flag.id}"}
                class="font-mono text-[11px] text-muted"
              >
                {flag_reason_label(row.reason)}
              </span>
            </div>
            <p :if={row.flag.description} class="mt-0.5 text-xs text-muted">
              {row.flag.description}
            </p>
          </div>

          <div class="flex shrink-0 items-center gap-3">
            <.button_group
              id={"account-flag-override-#{row.flag.id}"}
              label={"Override #{row.flag.name} for #{@account.name}"}
            >
              <.button
                :for={{state, value, label} <- @override_options}
                id={"account-flag-#{value}-#{row.flag.id}"}
                type="button"
                size="sm"
                variant={if(row.override == state, do: "primary", else: "outline")}
                aria-pressed={to_string(row.override == state)}
                phx-click="set_account_flag"
                phx-value-flag-id={row.flag.id}
                phx-value-state={value}
              >
                {label}
              </.button>
            </.button_group>
          </div>
        </div>
      </div>
    </.panel>
    """
  end

  attr :account, :map, required: true
  attr :member_count, :integer, required: true
  attr :role_count, :integer, required: true

  defp status_section(assigns) do
    ~H"""
    <.panel
      id="account-status-panel"
      title="Status & access"
      class="settings-panel"
      phx-hook=".StatusActionFocus"
    >
      <:actions>
        <.status_badge
          id="account-status-panel-badge"
          kind={if(@account.status == :active, do: "primary", else: "error")}
          dot
        >
          {status_label(@account.status)}
        </.status_badge>
      </:actions>

      <p class="settings-panel-lead">
        Suspending an account immediately blocks dashboard pages, active sessions, service
        account credentials, MCP, and OAuth without deleting any members, roles, or data.
      </p>

      <div class="space-y-4 p-4">
        <.notice
          :if={@account.status == :suspended}
          id="account-suspended-notice"
          kind="warning"
        >
          This account is currently suspended. Reactivate it below to restore access for its
          members, service account credentials, and integrations.
        </.notice>

        <.list>
          <:item title="Name">{@account.name}</:item>
          <:item title="Slug">
            <.tag>{@account.slug}</.tag>
          </:item>
          <:item title="Time zone">
            <span class="font-mono text-xs">{@account.time_zone}</span>
          </:item>
          <:item title="Members">
            <span class="font-mono text-xs tabular-nums">{@member_count}</span>
          </:item>
          <:item title="Roles">
            <span class="font-mono text-xs tabular-nums">{@role_count}</span>
          </:item>
          <:item title="Created">
            <span class="font-mono text-xs tabular-nums">
              {Calendar.strftime(@account.inserted_at, "%Y-%m-%d %H:%M")} UTC
            </span>
          </:item>
        </.list>
      </div>

      <div class="settings-footer">
        <%= if @account.status == :active do %>
          <span class="text-xs text-muted">
            Members lose access right away; data stays intact.
          </span>
          <.button
            id="ask-suspend-account"
            type="button"
            variant="outline"
            size="sm"
            icon="hero-no-symbol-mini"
            phx-click="ask_suspend_account"
          >
            Suspend account
          </.button>
        <% else %>
          <span class="text-xs text-muted">
            Restores dashboard, API, MCP, and OAuth access immediately.
          </span>
          <.button
            id="reactivate-account"
            type="button"
            variant="primary"
            size="sm"
            icon="hero-check-circle-mini"
            phx-click="reactivate_account"
            phx-disable-with="Reactivating..."
          >
            Reactivate account
          </.button>
        <% end %>
      </div>
    </.panel>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".StatusActionFocus">
      export default {
        mounted() {
          this.handleEvent("focus_status_action", ({ id }) => {
            requestAnimationFrame(() => document.getElementById(id)?.focus());
          });
        }
      };
    </script>
    """
  end
end

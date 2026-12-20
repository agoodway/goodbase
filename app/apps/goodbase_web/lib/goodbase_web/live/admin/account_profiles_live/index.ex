defmodule GoodBaseWeb.Admin.AccountProfilesLive.Index do
  @moduledoc "Operator controls for account profiles, access, exceptions and history."
  use GoodBaseWeb, :live_view
  alias GoodBase.AccountProfiles
  alias GoodBase.AccountProfiles.{Command, Input, Query}
  alias GoodBase.FeatureFlags
  alias GoodBaseWeb.Admin.AccountProfilesLive.Spending

  @impl true
  def mount(_, _, socket) do
    socket =
      attach_hook(socket, :operator, :handle_event, fn _, _, socket ->
        case FeatureFlags.authorize_superadmin(socket.assigns.current_scope) do
          :ok -> {:cont, socket}
          _ -> {:halt, redirect(socket, to: ~p"/")}
        end
      end)

    {:ok,
     assign(socket,
       dialog: nil,
       spending: nil,
       page_title: "Account profiles",
       search: "",
       unreviewed: false,
       page: 1,
       section: "list_operations"
     )}
  end

  @impl true
  def handle_params(params, _, socket) do
    target = Map.take(params, ["account_id", "profile_id"])

    if map_size(target) > 1 or Enum.any?(target, fn {_, id} -> Ecto.UUID.cast(id) == :error end),
      do: raise(GoodBaseWeb.NotFoundError)

    {:noreply,
     socket
     |> assign(target: target, section: "list_operations", page: 1, search: "", unreviewed: false)
     |> clear()
     |> load()}
  end

  defp clear(socket),
    do:
      assign(socket,
        dialog: nil,
        preview: nil,
        command: nil,
        draft: to_form(socket.assigns.target, as: :command)
      )

  defp load(%{assigns: %{section: "spending"}} = socket) do
    current = socket.assigns.spending

    spending(
      socket,
      if(current, do: current.page, else: 1),
      if(current, do: current.offset, else: 0)
    )
  end

  defp load(socket) do
    socket = socket |> assign(:spending, nil) |> Spending.schedule()
    a = socket.assigns
    profile = a.target["profile_id"]
    account = a.target["account_id"]
    profiles = all_pages(a, %Query{action: "list", page_size: 100})

    selected =
      cond do
        profile ->
          read(a, %Query{action: "inspect", profile_id: profile}).items |> List.first()

        account ->
          read(a, %Query{action: "list_assignments", account_id: account}).items |> List.first()

        true ->
          %{label: "Installation defaults"}
      end

    if is_nil(selected), do: raise(GoodBaseWeb.NotFoundError)

    query = %Query{
      action: a.section,
      profile_id: profile,
      account_id: account,
      search: a.search,
      unreviewed: a.unreviewed,
      page: a.page,
      page_size: 25
    }

    data =
      if a.section == "list_operations" do
        rows = all_pages(a, %{query | page: 1, page_size: 100})
        by_surface = Enum.group_by(rows, & &1.surface)
        api = Map.get(by_surface, :api, [])
        mcp = Map.get(by_surface, :mcp, [])
        offset = (a.page - 1) * 25

        %{
          items: Enum.slice(api, offset, 25) ++ Enum.slice(mcp, offset, 25),
          total: max(length(api), length(mcp))
        }
      else
        read(a, query)
      end

    assign(socket,
      profiles: profiles,
      selected: selected,
      data: data,
      groups: Enum.group_by(data.items, &Map.get(&1, :group))
    )
  end

  @impl true
  def handle_info(
        {:timeout, ref, :refresh_spending},
        %{assigns: %{spending_timer: ref, section: "spending"}} = socket
      ) do
    case FeatureFlags.authorize_superadmin(socket.assigns.current_scope) do
      :ok -> {:noreply, socket |> clear() |> load()}
      _ -> {:noreply, redirect(socket, to: ~p"/")}
    end
  end

  def handle_info({:timeout, _, :refresh_spending}, socket), do: {:noreply, socket}

  defp spending(socket, page, offset) do
    a = socket.assigns
    data = Spending.load(a.current_scope, a.target, page, true, offset)
    if is_nil(data), do: raise(GoodBaseWeb.NotFoundError)

    assign(socket,
      spending: data,
      dialog: nil,
      section: "spending",
      data: %{total: 0, items: []},
      page: 1
    )
    |> Spending.schedule()
  end

  defp all_pages(a, q) do
    result = read(a, q)

    if result.total > q.page * q.page_size do
      result.items ++ all_pages(a, %{q | page: q.page + 1})
    else
      result.items
    end
  end

  defp read(a, q) do
    case AccountProfiles.query(a.current_scope, q) do
      {:ok, result} -> result
      _ -> raise GoodBaseWeb.NotFoundError
    end
  end

  @impl true
  def handle_event("filter", %{"filter" => filter}, socket) do
    {:noreply,
     socket
     |> assign(search: filter["search"], unreviewed: filter["unreviewed"] == "true", page: 1)
     |> load()}
  end

  def handle_event("section", %{"name" => "spending"}, socket),
    do: {:noreply, spending(clear(socket), 1, 0)}

  def handle_event("section", %{"name" => action}, socket) do
    if action in Query.actions() do
      {:noreply,
       socket |> assign(section: action, page: 1, search: "", unreviewed: false) |> load()}
    else
      {:noreply, socket}
    end
  end

  def handle_event("monthly-preview", %{"monthly" => params}, socket) do
    case Spending.command(socket.assigns.target, params) do
      {:ok, cmd} -> show_preview(assign(socket, :return_focus, "#monthly-submit"), cmd)
      {:error, reason} -> failed(socket, reason)
    end
  end

  def handle_event(
        event,
        %{"step" => step},
        %{assigns: %{section: "spending", spending: data}} = socket
      )
      when event in ["spending-month", "spending-page"] and step in ["1", "-1"] do
    {page, offset} = Spending.navigate(data, event, String.to_integer(step))
    {:noreply, spending(socket, page, offset)}
  end

  def handle_event(
        "spending-dialog",
        params,
        %{assigns: %{section: "spending", spending: data}} = socket
      ) do
    dialog =
      case params["mode"] do
        "pause" when not is_nil(data.policy) -> {:pause, data.policy}
        "policy" when not is_nil(data.policy) -> {:policy, data.policy}
        "resolve" -> resolve_dialog(data.calls.items, params["id"])
        _ -> nil
      end

    {:noreply, assign(socket, :dialog, dialog)}
  end

  def handle_event("spending-close", _, socket), do: {:noreply, assign(socket, :dialog, nil)}

  def handle_event(
        "spending-submit",
        %{"control" => params},
        %{assigns: %{section: "spending", dialog: dialog}} = socket
      )
      when not is_nil(dialog) and is_map(params) do
    result = Spending.submit(socket.assigns.current_scope, dialog, params)
    socket = load(clear(socket))

    case result do
      {:ok, _} ->
        {:noreply, put_flash(socket, :info, "Spending updated.")}

      {:error, :stale} ->
        {:noreply, put_flash(socket, :error, "Revision changed. Review the latest values.")}

      _ ->
        {:noreply,
         put_flash(socket, :error, "Check the limits, reason or provider evidence and try again.")}
    end
  end

  def handle_event("page", %{"step" => step}, socket) when step in ["1", "-1"] do
    {:noreply,
     socket |> assign(page: max(1, socket.assigns.page + String.to_integer(step))) |> load()}
  end

  def handle_event("quick", %{"key" => key, "policy" => value}, socket) do
    action =
      case value do
        "inherit" -> "reset_policy"
        "review" -> "mark_reviewed"
        _ -> "set_operation"
      end

    params =
      Map.merge(if(action == "mark_reviewed", do: %{}, else: socket.assigns.target), %{
        "action" => action,
        "key" => key,
        "value" => value
      })

    preview(assign(socket, :return_focus, "#" <> quick_id(key, value)), params)
  end

  def handle_event("preview", %{"command" => params}, socket),
    do: preview(assign(socket, :return_focus, "#profile-submit"), params)

  def handle_event("diff", %{"step" => step}, %{assigns: %{command: %Command{} = cmd}} = socket)
      when step in ["1", "-1"] do
    show_preview(
      socket,
      %{cmd | page: max(1, cmd.page + String.to_integer(step))},
      socket.assigns.preview.token
    )
  end

  def handle_event("apply", _, %{assigns: %{preview: %{token: token}, command: cmd}} = socket) do
    case AccountProfiles.apply_change(socket.assigns.current_scope, cmd, token) do
      {:ok, _} ->
        s = socket |> clear() |> put_flash(:info, "Change applied.")

        if cmd.action == "delete" do
          {:noreply, push_patch(s, to: ~p"/admin/account-profiles")}
        else
          {:noreply, load(s)}
        end

      {:error, error} ->
        failed(socket, error)
    end
  end

  def handle_event("cancel", _, socket), do: {:noreply, clear(socket)}
  def handle_event(_, _, socket), do: {:noreply, socket}

  defp resolve_dialog(items, id) do
    case Enum.find(items, &(&1.id == id and &1.state in ["estimated", "uncertain"])) do
      nil -> nil
      row -> {:resolve, row}
    end
  end

  defp preview(socket, params) do
    s = assign(socket, draft: to_form(params, as: :command))
    {reset, params} = Map.pop(params, "reset_exceptions")
    params = if reset == "true", do: Map.put(params, "retain_keys", []), else: params
    attrs = params |> Map.reject(fn {_, v} -> v == "" end) |> Map.new(&decode/1)

    attrs =
      if attrs["action"] in ~w(reset_override reset_global reset_policy cancel_temporary),
        do: Map.delete(attrs, "value"),
        else: attrs

    case Input.command(attrs) do
      {:ok, cmd} -> show_preview(s, cmd)
      {:error, error} -> failed(s, error)
    end
  end

  defp decode({k, v}) when k in ["account_ids", "retain_keys"] and is_binary(v),
    do: {k, String.split(v, ~r/[\s,]+/, trim: true)}

  defp decode({"internal", v}), do: {"internal", v in ["true", true]}

  defp decode({k, v}) when k in ["value", "values"] and is_binary(v) do
    case Jason.decode(v) do
      {:ok, val} -> {k, val}
      _ -> {k, v}
    end
  end

  defp decode(field), do: field

  defp show_preview(socket, cmd, token \\ nil) do
    case AccountProfiles.preview(socket.assigns.current_scope, cmd) do
      {:ok, p} when is_nil(token) or p.token == token ->
        {:noreply, assign(socket, preview: p, command: cmd)}

      {:ok, _} ->
        failed(socket, :stale_preview)

      {:error, error} ->
        failed(socket, error)
    end
  end

  defp failed(socket, error) do
    message =
      case error do
        :invalid_amount ->
          "Enter a USD amount with up to nine decimal places."

        :stale_preview ->
          "Policy changed. Preview again before applying."

        :file_owned ->
          "This profile is managed in configuration. Edit the file or duplicate the profile."

        :reason_required ->
          "Enter a reason for this exception."

        :invalid_expiry ->
          "Choose a future date with a time zone offset."

        _ ->
          "Check the requested change (#{inspect(error)})."
      end

    socket = if error == :stale_preview, do: load(socket), else: socket
    {:noreply, socket |> assign(preview: nil, command: nil) |> put_flash(:error, message)}
  end

  defp title(str), do: str |> String.replace("_", " ") |> String.capitalize()

  defp display("spending.monthly." <> _, v) when (is_integer(v) and v >= 0) or v == "unlimited",
    do: Spending.usd(v)

  defp display(_, v), do: format(v)
  defp format(nil), do: "—"
  defp format(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp format(%NaiveDateTime{} = dt), do: NaiveDateTime.to_iso8601(dt)
  defp format(v) when is_binary(v), do: v
  defp format(v), do: Jason.encode!(v)

  defp sections(account) do
    base =
      ~w(list_operations spending list list_assignments list_overrides inspect_sources read_alert_policy inspect_history)

    if account, do: base ++ Query.account_actions(), else: base
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin
      flash={@flash}
      current_scope={@current_scope}
      title="Account profiles"
      active={:account_profiles}
    >
      <:actions>
        <.button patch={~p"/admin/account-profiles"}>Installation defaults</.button>
      </:actions>
      <.header>
        {@selected[:name] || @selected.label}
        <:subtitle>
          {if @selected[:name],
            do: "Account · #{@selected.key || "No profile"}",
            else: @selected[:ownership] || "Changes affect accounts that inherit these values."}
        </:subtitle>
      </.header>
      <div class="flex flex-wrap gap-2" role="group" aria-label="Profile sections">
        <.button
          :for={name <- sections(@target["account_id"])}
          aria-pressed={to_string(name == @section)}
          size="sm"
          variant={if name == @section, do: "soft", else: "ghost"}
          phx-click="section"
          phx-value-name={name}
        >{if name == "list", do: "Profiles", else: title(name)}</.button>
      </div>
      <.panel
        :if={@preview}
        id="profile-preview"
        tabindex="-1"
        aria-label="Review change"
        phx-mounted={JS.push_focus(to: @return_focus) |> JS.focus()}
        phx-remove={JS.pop_focus()}
        title={"Review · #{title(@command.action)}"}
      >
        <p>{@preview.affected_count} accounts · {@preview.total} effective values</p>
        <p class="break-all">
          {@command.key} {if @command.value != nil, do: display(@command.key, @command.value)} {@command.label} {@command.expires_at}
        </p>
        <p :if={@command.values != nil} class="break-all">
          Profile values · {format(@command.values)}
        </p>
        <p :for={id <- @command.account_ids} class="break-all">Account · {id}</p>
        <p :if={@command.replacement_id} class="break-all">Replacement · {@command.replacement_id}</p>
        <p :if={@command.profile_id} class="break-all">Profile · {@command.profile_id}</p>
        <p :if={@command.account_id} class="break-all">Account · {@command.account_id}</p>
        <p :if={@command.retain_keys != nil}>
          {if @command.retain_keys == [],
            do: "Remove all account exceptions",
            else: "Keep only " <> Enum.join(@command.retain_keys, ", ")}
        </p>
        <p :if={@command.reason}>
          {@command.reason} {if @command.internal, do: "· Internal"}
        </p>
        <.notice :for={warning <- @preview.warnings} kind="warning">
          {title(to_string(warning))}
        </.notice>
        <.table id="profile-diffs" rows={@preview.diffs}>
          <:col :let={r} label="Account"><code class="break-all">{r.account_id}</code></:col>
          <:col :let={r} label="Key"><code class="break-all">{r.key}</code></:col>
          <:col :let={r} label="Before">{display(r.key, r.before.value)} · {r.before.source}</:col>
          <:col :let={r} label="After">{display(r.key, r.after.value)} · {r.after.source}</:col>
          <:col :let={r} label="At expiry">
            {if r.fallback, do: display(r.key, r.fallback.value), else: "—"}
          </:col>
        </.table>
        <.button :if={@command.page > 1} phx-click="diff" phx-value-step="-1">Previous changes</.button>
        <.button :if={@command.page * 50 < @preview.total} phx-click="diff" phx-value-step="1">Next changes</.button>
        <.form_actions>
          <.button phx-click="cancel" variant="ghost">Cancel</.button>
          <.button
            id="profile-apply"
            variant="primary"
            phx-click="apply"
            phx-disable-with="Applying…"
          >Apply change</.button>
        </.form_actions>
      </.panel>
      <.panel :if={@section == "list_operations"} title="Operation access">
        <.form
          for={%{}}
          as={:filter}
          id="profile-search"
          phx-submit="filter"
          class="flex flex-wrap gap-3 items-end"
        >
          <.input
            name="filter[search]"
            id="operation-search"
            type="search"
            label="Find an operation or group"
            value={@search}
          />
          <.input
            name="filter[unreviewed]"
            id="unreviewed"
            type="checkbox"
            checked={@unreviewed}
            label="Unreviewed only"
          />
          <.button type="submit">Search</.button>
        </.form>
        <.table id="operations" rows={[{nil, []} | Enum.sort(@groups)]}>
          <:col :let={{group, _}} label="Group">{group || "All operations"}</:col>
          <:col :let={{group, ops}} label="REST API">
            <.access group={group} surface={:api} ops={ops} />
          </:col>
          <:col :let={{group, ops}} label="MCP">
            <.access group={group} surface={:mcp} ops={ops} />
          </:col>
        </.table>
      </.panel>
      <Spending.panel_view :if={@section == "spending"} data={@spending} />
      <Spending.dialog :if={@section == "spending" && @dialog} dialog={@dialog} />
      <.panel :if={@section not in ["list_operations", "spending"]} title={title(@section)}>
        <.table id="profile-results" rows={@data.items} empty={@data.items == []}>
          <:col :let={row} label="Item">
            <.button :if={@section == "list"} patch={~p"/admin/account-profiles?profile_id=#{row.id}"}>{row.label}</.button>
            <.button
              :if={@section == "list_assignments"}
              patch={~p"/admin/account-profiles?account_id=#{row.account_id}"}
            >{row.name}</.button>
            <span :if={@section not in ["list", "list_assignments"]}>{row[:key] || row[:inserted_at]}</span>
          </:col>
          <:col :let={row} label="Details">
            <.list>
              <:item :for={{key, value} <- details(row)} title={title(to_string(key))}>
                <span class="break-all">{format(value)}</span>
              </:item>
            </.list>
          </:col>
          <:empty_state>No matching records.</:empty_state>
        </.table>
      </.panel>
      <.button_group>
        <.button :if={@page > 1} phx-click="page" phx-value-step="-1" variant="outline">Previous</.button>
        <.button :if={@data.total > @page * 25} phx-click="page" phx-value-step="1" variant="outline">Next</.button>
      </.button_group>
      <div hidden={@preview != nil or @section == "spending"}>
        <.editor draft={@draft} profiles={@profiles} />
      </div>
    </Layouts.admin>
    """
  end

  defp details(%{payload: event}), do: Map.take(event, ~w(action actor_id command result))
  defp details(row), do: Map.drop(row, [:inserted_at, :updated_at, :generation, :revision])

  defp access(assigns) do
    ops = Enum.filter(assigns.ops, &(&1.surface == assigns.surface))

    key =
      if assigns.group,
        do: "#{assigns.surface}.group.#{assigns.group}",
        else: to_string(assigns.surface)

    assigns = assign(assigns, rows: ops, key: key)

    ~H"""
    <div :if={is_nil(@group) or @rows != []} class="space-y-3">
      <.choices policy={@key} />
      <div :for={op <- @rows} class="space-y-1">
        <code class="break-all">{op.id}</code>
        <p :if={op.path} class="text-muted break-all">{op.method} {op.path}</p>
        <p>
          {if op.value, do: title(op.value), else: "Invalid"} · {op.source}
          <span class="break-all">{op.source_key}</span>
        </p>
        <.status_badge :if={op.locked}>Locked</.status_badge>
        <.choices :if={!op.locked} policy={op.key} />
        <.button
          :if={!op.reviewed}
          size="sm"
          variant="ghost"
          phx-click="quick"
          id={quick_id(op.key, "review")}
          phx-value-key={op.key}
          phx-value-policy="review"
          aria-label={"Mark #{op.key} reviewed"}
        >Mark reviewed</.button>
      </div>
    </div>
    """
  end

  defp quick_id(key, value),
    do: "profile-" <> value <> "-" <> Base.url_encode64(key, padding: false)

  defp choices(assigns) do
    ~H"""
    <div class="flex flex-wrap gap-1">
      <.button
        :for={
          {label, value} <- [
            {"Allow", "allow"},
            {"Read only", "read_only"},
            {"Deny", "deny"},
            {"Reset", "inherit"}
          ]
        }
        size="sm"
        variant="outline"
        phx-click="quick"
        id={quick_id(@policy, value)}
        phx-value-key={@policy}
        phx-value-policy={value}
        aria-label={"#{label} #{@policy}"}
      >{label}</.button>
    </div>
    """
  end

  defp editor(assigns) do
    assigns =
      assign(assigns,
        options: Enum.map(assigns.profiles, &{&1.label, &1.id}),
        actions: Enum.map(Command.actions(), &{title(&1), &1})
      )

    ~H"""
    <.panel title="Profile and policy editor">
      <.form for={@draft} id="profile-command" phx-submit="preview">
        <div class="grid gap-4 sm:grid-cols-2 lg:grid-cols-3">
          <.input field={@draft[:action]} type="select" label="Action" options={@actions} />
          <.input
            field={@draft[:profile_id]}
            type="select"
            label="Profile"
            prompt="No profile"
            options={@options}
          />
          <.input field={@draft[:account_id]} label="Account ID" />
          <.input field={@draft[:key]} label="Profile or policy key" />
          <.input field={@draft[:label]} label="Profile name" />
          <.input
            field={@draft[:value]}
            label="Value"
            hint="allow, read_only, deny, a limit or a JSON value."
          />
          <.input
            field={@draft[:values]}
            label="Profile values (JSON)"
            type="textarea"
            placeholder={~s({"api":"allow"})}
          />
          <.input field={@draft[:reason]} label="Reason" />
          <.input
            field={@draft[:expires_at]}
            label="Expires at (with time zone)"
            placeholder="2030-06-01T09:00:00-04:00"
          />
          <.input field={@draft[:internal]} type="checkbox" label="Internal exception" />
          <.input
            field={@draft[:replacement_id]}
            type="select"
            label="Replacement on deletion"
            prompt="No replacement"
            options={@options}
          />
          <.input
            field={@draft[:account_ids]}
            label="Bulk account IDs"
            hint="Separate IDs with commas."
          />
          <.input
            field={@draft[:retain_keys]}
            label="Exceptions to keep on assignment"
            hint="Leave blank to keep all, or list keys separated by commas."
          />
          <.input
            field={@draft[:reset_exceptions]}
            type="checkbox"
            label="Remove all exceptions on assignment"
          />
        </div>
        <.form_actions>
          <.button
            id="profile-submit"
            type="submit"
            variant="primary"
            phx-disable-with="Preparing preview…"
          >Preview change</.button>
        </.form_actions>
      </.form>
    </.panel>
    """
  end
end

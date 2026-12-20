defmodule GoodBaseWeb.PluginRulesLive do
  @moduledoc "Account rule management and synthetic previews for authorized human members."
  use GoodBaseWeb, :live_view

  on_mount {GoodBaseWeb.UserAuth, :refuse_while_impersonating}
  on_mount {GoodBaseWeb.UserAuth, {:require_permission, "hooks:manage_rules"}}

  alias GoodBase.Hooks.RuleEngine
  alias GoodBase.Hooks.RuleEngine.Mapper
  alias GoodBaseWeb.PluginRuleForm, as: Editor

  @impl true
  def handle_params(params, _, socket) do
    socket =
      assign(socket,
        active_nav: :plugin_rules,
        page_title: "Rules",
        confirming: nil,
        rules: nil,
        editor: nil,
        rule: nil,
        errors: [],
        preview: nil
      )

    {:noreply, load(socket, socket.assigns.live_action, params)}
  end

  defp load(socket, :index, _) do
    case RuleEngine.list(socket.assigns.current_scope) do
      {:ok, rules} -> assign(socket, rules: rules)
      _ -> denied(socket)
    end
  end

  defp load(socket, action, params) do
    scope = socket.assigns.current_scope

    with {:ok, catalog, rule} <- editable(scope, action, params["id"]) do
      editor = Editor.new(catalog, rule && rule.definition)

      socket
      |> assign(
        catalog: catalog,
        rule: rule,
        page_title: if(rule, do: "Edit rule", else: "New rule")
      )
      |> show_form(editor, [])
    else
      {:error, :unauthorized} ->
        denied(socket)

      _ ->
        back(
          socket,
          :error,
          "Rule unavailable. Check your grants and disable the rule before editing."
        )
    end
  end

  defp editable(scope, :new, _), do: RuleEngine.editor(scope, nil)

  defp editable(scope, :edit, id) do
    case RuleEngine.editor(scope, id) do
      {:ok, _, %{definition: _, enabled: false}} = ok -> ok
      {:error, :unauthorized} = error -> error
      _ -> {:error, :unavailable}
    end
  end

  @doc "Discard any pending edit or confirmation when membership or plugin bindings change."
  def permissions_changed(socket),
    do: back(socket, :error, "Access or plugin settings changed. Review the rules again.")

  @impl true
  def handle_event(event, params, %{assigns: %{live_action: :index}} = socket) do
    {:noreply, manage(socket, event, params)}
  end

  def handle_event(event, %{"rule_secret" => params} = payload, socket)
      when event in ~w(validate submit) do
    %{current_scope: scope, catalog: catalog, rule: rule, editor: editor} = socket.assigns

    with {:ok, ^catalog, ^rule} <- editable(scope, socket.assigns.live_action, rule && rule.id),
         true <- payload["layout"] == socket.assigns.layout_token,
         {:ok, next} <- Editor.change(catalog, editor, params) do
      intent = if event == "validate", do: "validate", else: payload["intent"]
      {:noreply, validate(socket, next, intent)}
    else
      {:error, :unauthorized} ->
        {:noreply, denied(socket)}

      {:error, :limit} ->
        {:noreply, put_flash(socket, :error, rule_error(:limit))}

      invalid when invalid in [false, {:error, :invalid}] ->
        {:noreply, put_flash(socket, :error, "Check the current fields and try again.")}

      _ ->
        {:noreply, back(socket, :error, rule_error(:stale_revision))}
    end
  end

  def handle_event(_, _, socket), do: {:noreply, permissions_changed(socket)}

  defp manage(socket, "cancel", _), do: load(socket, :index, %{}) |> assign(confirming: nil)

  defp manage(socket, "delete", _) do
    case socket.assigns.confirming do
      %{id: id, revision: rev} ->
        finish(socket, RuleEngine.delete(socket.assigns.current_scope, id, rev), "Rule deleted.")

      _ ->
        permissions_changed(socket)
    end
  end

  defp manage(socket, event, %{"id" => id, "revision" => rev}) do
    scope = socket.assigns.current_scope

    with %{revision: revision} = row <- Enum.find(socket.assigns.rules, &(&1.id == id)),
         true <- to_string(revision) == rev,
         {:ok, ^row} <- RuleEngine.fetch(scope, id) do
      transition(socket, event, row)
    else
      _ -> back(socket, :error, rule_error(:stale_revision))
    end
  end

  defp manage(socket, _, _), do: permissions_changed(socket)

  defp transition(socket, "ask", %{enabled: false} = row) do
    socket |> load(:index, %{}) |> assign(confirming: row)
  end

  defp transition(socket, "disable", %{enabled: true} = row), do: toggle(socket, row, false)

  defp transition(socket, "enable", %{enabled: false, definition: _} = row),
    do: toggle(socket, row, true)

  defp transition(socket, _, _), do: permissions_changed(socket)

  defp toggle(socket, row, enabled) do
    result = RuleEngine.set_enabled(socket.assigns.current_scope, row.id, row.revision, enabled)
    finish(socket, result, if(enabled, do: "Rule enabled.", else: "Rule disabled."))
  end

  defp validate(socket, %{doc: nil} = editor, _), do: show_form(socket, editor, [])

  defp validate(socket, %{doc: %{"priority" => n}} = editor, _) when n not in 0..999,
    do: show_form(socket, editor, [%{path: "/priority", code: :invalid}])

  defp validate(socket, editor, intent) do
    case RuleEngine.validate(socket.assigns.current_scope, editor.doc) do
      {:ok, _} -> submit(show_form(socket, editor, []), intent, socket.assigns.rule, editor)
      {:error, {:invalid, errors}} -> show_form(socket, editor, errors)
      _ -> permissions_changed(socket)
    end
  end

  defp submit(socket, "validate", _, _), do: socket

  defp submit(socket, "preview", rule, editor) do
    attrs = if rule, do: Map.take(rule, [:id, :revision]), else: %{}

    case RuleEngine.preview(
           socket.assigns.current_scope,
           Map.put(attrs, :document, editor.doc),
           editor.sample
         ) do
      {:ok, result} ->
        assign(socket, preview: result.rules)

      {:error, {:invalid, errors}} ->
        assign(socket, errors: sample_errors(errors, editor))

      {:error, reason} when reason in [:conflict, :inactive, :incompatible, :limit] ->
        put_flash(socket, :error, rule_error(reason))

      _ ->
        permissions_changed(socket)
    end
  end

  defp submit(socket, "save", rule, editor) do
    scope = socket.assigns.current_scope

    result =
      if rule,
        do: RuleEngine.replace(scope, rule.id, rule.revision, editor.doc),
        else: RuleEngine.create(scope, editor.doc)

    finish(socket, result, "Rule saved disabled. Enable it when ready.")
  end

  defp submit(socket, _, _, _), do: permissions_changed(socket)

  defp sample_errors([%{path: "/sample"}] = errors, editor) do
    invalid =
      for {id, value} <- editor.sample,
          not Mapper.scalar?(value, editor.choice.fields[id]),
          do: %{path: "/sample/#{id}/value", code: :invalid}

    if invalid == [], do: errors, else: invalid
  end

  defp sample_errors(errors, _), do: errors

  defp show_form(socket, editor, errors) do
    previous = socket.assigns.editor

    token =
      if previous && previous.choice == editor.choice &&
           Map.keys(previous.params) == Map.keys(editor.params),
         do: socket.assigns.layout_token,
         else: Ecto.UUID.generate()

    assign(socket,
      layout_token: token,
      editor: editor,
      form: to_form(editor.params, as: :rule_secret),
      errors: errors,
      preview: nil
    )
  end

  defp finish(socket, {:ok, _}, text), do: back(socket, :info, text)

  defp finish(socket, {:error, :incompatible}, _),
    do: put_flash(socket, :error, rule_error(:incompatible))

  defp finish(socket, {:error, reason}, _), do: back(socket, :error, rule_error(reason))

  defp back(socket, kind, text),
    do:
      socket
      |> put_flash(kind, text)
      |> push_navigate(
        to: ~p"/dashboard/accounts/#{socket.assigns.current_account.slug}/plugin-rules"
      )

  defp denied(socket),
    do:
      socket
      |> put_flash(:error, "Rule access unavailable.")
      |> push_navigate(to: ~p"/dashboard/accounts/#{socket.assigns.current_account.slug}")

  defp rule_error(:stale_revision),
    do: "The rule or your access changed. Reopen the current revision."

  defp rule_error(:conflict),
    do: "Another rule or handler reserves this action. Resolve the conflict first."

  defp rule_error(:limit), do: "Rule limit reached. Reduce the number of rules or conditions."

  defp rule_error(:incompatible),
    do:
      "An installed plugin is missing or incompatible. Ask an administrator to check plugin settings."

  defp rule_error(:inactive), do: "A required provider is inactive. Check plugin settings."
  defp rule_error(:out_of_range), do: "Enter a value within the allowed range."
  defp rule_error(:invalid_mapping), do: "Choose a compatible field or constant."
  defp rule_error(:invalid), do: "Check the field type, value and limits."
  defp rule_error(_), do: "Rule unavailable. Check access and plugin settings."

  @impl true
  def render(assigns) do
    ~H"""
    <div id="plugin-rules" class="min-w-0 space-y-6 [overflow-wrap:anywhere]">
      <.header icon="hero-adjustments-horizontal">
        {@page_title}
        <:subtitle>{@current_account.name}</:subtitle>
        <:actions>
          <.button
            :if={@rules}
            id="new-rule"
            variant="primary"
            navigate={~p"/dashboard/accounts/#{@current_account.slug}/plugin-rules/new"}
          >New rule</.button>
          <.button
            :if={@editor}
            navigate={~p"/dashboard/accounts/#{@current_account.slug}/plugin-rules"}
          >All rules</.button>
        </:actions>
      </.header>
      <.empty_state :if={@rules == []}>
        No rules yet. Choose New rule to set up a trigger.
      </.empty_state>
      <.table :if={@rules not in [nil, []]} id="rule-list" rows={@rules} row_id={&"rule-#{&1.id}"}>
        <:col :let={r} label="Trigger">
          {r.hook_key}
          <p class="text-muted">Priority {r.priority} · Revision {r.revision}</p>
        </:col>
        <:col :let={r} label="Action">{action_name(r)}</:col>
        <:col :let={r} label="State">
          <.status_badge>{if r.enabled, do: "Enabled", else: "Disabled"}</.status_badge>
        </:col>
        <:col :let={r} label="Effective status">
          <.status_badge kind={if r.status == :ready, do: "primary", else: "neutral"}>
            {status(r.status)}
          </.status_badge>
          <p :if={!r[:definition]}>Definition unavailable. Check grants or restore the provider.</p>
          <p :if={r.enabled}>Disable before editing or deleting.</p>
          <p :if={r.status in [:inactive, :stale_binding]}>
            Check the provider, then disable and enable again to bind the current version.
          </p>
        </:col>
        <:action :let={r}>
          <.button
            :if={r.enabled}
            id={"disable-#{r.id}"}
            phx-click="disable"
            phx-value-id={r.id}
            phx-value-revision={r.revision}
            phx-disable-with="Disabling…"
            aria-label={"Disable rule #{r.id}"}
          >Disable</.button>
          <.button
            :if={!r.enabled && r[:definition]}
            id={"edit-#{r.id}"}
            navigate={~p"/dashboard/accounts/#{@current_account.slug}/plugin-rules/#{r.id}/edit"}
            aria-label={"Edit rule #{r.id}"}
          >Edit</.button>
          <.button
            :if={!r.enabled && r[:definition]}
            id={"enable-#{r.id}"}
            phx-click="enable"
            phx-value-id={r.id}
            phx-value-revision={r.revision}
            phx-disable-with="Enabling…"
            aria-label={"Enable rule #{r.id}"}
          >Enable</.button>
          <.button
            :if={!r.enabled}
            id={"delete-#{r.id}"}
            variant="ghost"
            phx-click="ask"
            phx-value-id={r.id}
            phx-value-revision={r.revision}
            aria-label={"Delete rule #{r.id}"}
          >Delete</.button>
        </:action>
      </.table>
      <.confirm_dialog
        :if={@confirming}
        id="delete-rule"
        title="Delete rule?"
        confirm_label="Delete rule"
        on_cancel="cancel"
        on_confirm="delete"
      >
        Delete {action_name(@confirming)} on {@confirming.hook_key} for {@current_account.name} (revision {@confirming.revision}, {@confirming.id})? This cannot be undone.
      </.confirm_dialog>
      <.empty_state :if={@editor && @catalog == []}>
        No actions available. Ask an administrator to check your grants and installed providers.
      </.empty_state>
      <.form
        :if={@editor && @catalog != []}
        for={@form}
        id="rule-form"
        phx-change="validate"
        phx-submit="submit"
        phx-auto-recover="ignore"
        novalidate
        class="space-y-5"
      >
        <.input type="hidden" name="layout" value={@layout_token} />
        <.panel title="Trigger">
          <div class="grid gap-4 md:grid-cols-2">
            <.input
              type="select"
              field={@form[:hook]}
              label="When this happens"
              options={@editor.triggers}
              prompt="Select a trigger"
            />
            <.input
              type="number"
              id="rule-priority"
              phx-debounce="250"
              name={@form[:priority].name}
              value={@form[:priority].value}
              errors={for e <- @errors, e.path == "/priority", do: "Enter a number from 0 to 999."}
              label="Priority"
              min="0"
              max="999"
              hint="0 to 999. Lower numbers run first."
            />
            <.input
              :if={@editor.actions != []}
              type="select"
              field={@form[:action]}
              label="Action"
              prompt="Select an action"
              options={@editor.actions}
            />
          </div>
        </.panel>
        <%= if @editor.doc do %>
          <.panel title="Conditions">
            <p :if={@editor.conditions == []}>Overrides always apply.</p>
            <.controls form={@form} controls={@editor.conditions} errors={@errors} />
          </.panel>
          <.panel :if={@editor.mappings != []} title="Action inputs">
            <.controls form={@form} controls={@editor.mappings} errors={@errors} />
          </.panel>
          <.notice :if={@errors != []} kind="error" id="rule-errors" role="alert">
            <p :for={e <- @errors}>
              {if e.path == "", do: "Rule", else: e.path} · {rule_error(e.code)}
            </p>
          </.notice>
          <.panel :if={@errors == []} title="Summary">
            <p id="rule-summary">{Editor.summary(@editor.doc)}</p>
          </.panel>
          <.panel title="Synthetic preview">
            <p class="mb-4">
              Use made-up values. No actions run. Runtime authority and domain validation remain unchecked.
            </p>
            <.controls form={@form} controls={@editor.samples} errors={@errors} />
            <.button
              class="mt-4"
              type="submit"
              id="preview-rule"
              name="intent"
              value="preview"
              phx-disable-with="Checking…"
            >Preview</.button>
            <div :if={@preview} id="rule-preview" aria-live="polite" class="mt-4 space-y-4">
              <div :for={r <- @preview}>
                <p>{r.id || "New rule"} · {status(r.eligibility)} · Match: {to_string(r.matched)}</p>
                <p :for={n <- r[:nodes] || []}>{n.path} · {to_string(n.result)}</p>
                <%= if r[:plan] do %>
                  <p>Planned {r.plan.key} ({r.plan.mode})</p>
                  <p :for={{key, v} <- r.plan.inputs}>{key} = {Jason.encode!(v)}</p>
                  <p :for={key <- r.plan.redacted}>{key} withheld</p>
                <% end %>
              </div>
            </div>
          </.panel>
          <.form_actions>
            <.button
              type="submit"
              id="save-rule"
              name="intent"
              value="save"
              variant="primary"
              phx-disable-with="Saving…"
            >Save disabled</.button>
          </.form_actions>
        <% end %>
      </.form>
    </div>
    """
  end

  defp controls(assigns) do
    ~H"""
    <div class="grid gap-4 md:grid-cols-2">
      <div :for={control <- @controls} class="min-w-0">
        <.input
          id={"rule" <> String.replace(control.key, "/", ":")}
          name={@form.name <> "[" <> control.key <> "]"}
          type={control.type}
          phx-debounce={if control.type in ~w(text number textarea), do: "250"}
          value={control.value}
          label={control.label}
          options={control[:options] || []}
          min={control[:min]}
          max={control[:max]}
          errors={for e <- @errors, error_key(e, @form.params) == control.key, do: rule_error(e.code)}
        />
      </div>
    </div>
    """
  end

  defp error_key(%{path: path, code: :out_of_range}, _), do: path <> "/value"

  defp error_key(%{path: path}, params) do
    if Map.has_key?(params, path <> "/value/0"), do: path <> "/value/0", else: path
  end

  defp action_name(%{definition: %{"then" => a}}), do: "#{a["provider"]} / #{a["key"]}"
  defp action_name(_), do: "Unavailable"
  defp status(:disabled), do: "Disabled"
  defp status(:ready), do: "Ready"
  defp status(:inactive), do: "Inactive"
  defp status(:stale_binding), do: "Stale binding"
  defp status(_), do: "Unavailable"
end

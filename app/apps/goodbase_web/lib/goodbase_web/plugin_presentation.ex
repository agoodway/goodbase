defmodule GoodBaseWeb.PluginPresentation do
  @moduledoc "Projects authorized plugin operations and redacted inventory into browser controls."
  alias GoodBase.Authorization
  alias GoodBase.Plugins.{Administration, Configuration, Surfaces}
  import Phoenix.Naming, only: [humanize: 1]

  @types %{"integer" => :integer, "string" => :string, "boolean" => :boolean}

  @doc "Builds dashboard pages and action schemas from authorized operation descriptors."
  def visible(scope, :dashboard) do
    with {:ok, plugins} <- Surfaces.visible(scope, :dashboard) do
      {:ok, for(plugin <- plugins, page <- plugin.pages, do: page(plugin, page))}
    end
  end

  defp page(plugin, page) do
    operations = Map.new(plugin.operations, &{&1["id"], &1})

    %{
      plugin_id: plugin.id,
      key: page.key,
      title: page.label,
      generation: plugin.generation,
      read: page.read,
      actions: Enum.map(page.actions, &action(operations[&1])),
      menu: [Map.take(page, [:key, :label, :order]) |> Map.put(:slot, :dashboard)]
    }
  end

  defp action(op) do
    fields =
      for {key, type} <- Enum.sort(op["input"]) do
        %{key: key, label: humanize(key), type: Map.fetch!(@types, type)}
      end

    %{operation: op["id"], label: humanize(op["id"]), fields: fields}
  end

  @doc "Formats validated scalar data as labeled details and preserves the read generation."
  def read(scope, id, key, %{} = input, :page) do
    with {:ok, result} <- Surfaces.read(scope, id, key, input, :page) do
      details = for {k, v} <- Enum.sort(result.data), do: {humanize(k), v}
      {:ok, %{generation: result.generation, details: details, columns: [], rows: []}}
    end
  end

  @doc "Projects deployment readiness and unavailable capabilities for administrators."
  def inventory(scope) do
    with {:ok, plugins} <- Administration.inventory(scope) do
      {:ok,
       for p <- plugins do
         %{
           id: p.id,
           version: p.version,
           activation: p.activation,
           assignments: assignment_label(p),
           readiness: if(p.ready, do: "Ready", else: "Blocked"),
           unavailable: keys(p.missing)
         }
       end}
    end
  end

  defp assignment_label(%{activation: :installation, enabled: true}), do: "Enabled"
  defp assignment_label(%{activation: :installation}), do: "Disabled"
  defp assignment_label(p), do: "#{p.assignments} accounts"

  @doc "Builds account plugin summaries keyed by plugin ID."
  def list(scope) do
    with {:ok, rows} <- Administration.list(scope), do: {:ok, Enum.map(rows, &summary/1)}
  end

  @doc "Builds a revision-bound editor with separate configuration and disable permissions."
  def get(scope, id) do
    with {:ok, row} <- Administration.get(scope, id) do
      installed = row.installed || %{}
      status = row.diagnostics
      {counts, code, time} = deliveries(status.deliveries)
      form = management(scope, row, true)

      {:ok,
       Map.merge(summary(row), %{
         manage: form.manage,
         disable: form.disable,
         ready: form.editable,
         revision: row.revision,
         generation: row.generation,
         contract_id: installed[:contract_id],
         settings_version: installed[:settings_version],
         fields: form.fields,
         secrets: form.secrets,
         capabilities: row.capabilities,
         available_capabilities: Enum.sort(installed[:capabilities] || []),
         permissions: keys(installed[:permissions]),
         operations: keys(installed[:operations]),
         hooks: installed[:hooks],
         workers: workers(status.workers),
         affected_workers: workers(status.workers, true),
         blockers: blockers(row),
         disable_impact: impact_step(status[:impact]),
         reconciliation: humanize(status.reconciliation),
         pending: status.reconciliation == :pending,
         rules: rules(status.rules),
         deliveries: counts,
         last_failure: code,
         failed_at: time
       })}
    end
  end

  @doc "Projects the current contract and scoped credential choices for human management."
  @spec management(map(), map(), boolean()) :: map()
  def management(scope, row, write?) do
    installed = row.installed || %{}
    {configure, disable} = management_permissions(scope, row, write?)
    fields = fields(installed, row)
    ready = configure and installed[:ready] == true and GoodBaseWeb.PluginForm.supported?(fields)
    secrets = slots(installed, row, if(ready, do: scope))

    %{
      manage: configure or disable,
      disable: disable,
      editable: ready and Enum.all?(secrets, &is_list(&1.choices)),
      fields: fields,
      secrets: secrets
    }
  end

  defp management_permissions(scope, %{mode: :account, host_managed: false} = row, true) do
    operation = if row.enabled, do: :configure, else: :enable

    {allowed?(scope, row.plugin_id, operation),
     row.enabled and allowed?(scope, row.plugin_id, :disable)}
  end

  defp management_permissions(_, _, _), do: {false, false}

  defp summary(row) do
    %{
      id: row.plugin_id,
      name: row.plugin_id,
      host_managed: row.host_managed,
      enabled: row.enabled,
      version: row.installed[:version] || "Unavailable",
      health: health(row)
    }
  end

  defp health(%{installed: nil}), do: "Missing package"
  defp health(%{installed: %{ready: false}}), do: "Blocked"
  defp health(%{status: {:blocked, _}}), do: "Blocked"
  defp health(%{diagnostics: %{reconciliation: :degraded}}), do: "Degraded"
  defp health(%{diagnostics: %{reconciliation: :unavailable}}), do: "Unknown"
  defp health(%{diagnostics: _}), do: "Ready"
  defp health(_), do: "Package ready"

  defp allowed?(scope, id, operation) do
    resource = %{operation: operation, plugin_id: id}
    match?({:ok, _}, Authorization.authorize(scope, "plugins:manage", resource))
  end

  defp fields(installed, row) do
    for {key, spec} <- Enum.sort(installed[:fields] || %{}) do
      Map.merge(Map.take(spec, [:type, :min, :max]), %{
        key: key,
        label: humanize(key),
        optional: spec[:required] == false,
        value: Map.get(row.settings, key, spec[:default])
      })
    end
  end

  defp slots(installed, row, scope) do
    for {key, required} <- Enum.sort(installed[:secret_slots] || %{}) do
      %{
        key: key,
        label: humanize(key),
        present: key in row.secret_slots,
        required: required,
        choices: if(scope, do: Configuration.choices(scope, row.plugin_id, key))
      }
    end
  end

  defp workers(list, desired_only \\ false)
  defp workers(:unavailable, _), do: nil

  defp workers(list, desired_only) do
    for w <- list, not desired_only or w.desired do
      label = if w.kind == :live, do: "Live consumer", else: "Worker"

      "#{label} #{w.key} (desired #{if w.desired, do: "on", else: "off"}, observed #{String.downcase(humanize(w.observed))})"
    end
  end

  defp rules(:restricted), do: "Ask a rule manager to review affected rules."
  defp rules(:unavailable), do: "Unavailable. Refresh before disabling."

  defp rules(rows) do
    for r <- rows, do: "#{r.hook_key} · #{r.id} · revision #{r.revision} · #{humanize(r.status)}"
  end

  defp deliveries(:unavailable), do: {nil, nil, nil}

  defp deliveries(d) do
    scope =
      if d.includes_rules, do: "Direct and rule action attempts", else: "Direct attempts only"

    counts =
      "#{scope} · #{d.applied} applied, #{d.duplicates} duplicate, #{d.retries} retryable, #{d.skipped} skipped, #{d.rejected} rejected"

    case d.last_failure do
      nil ->
        {counts, "None recorded", "—"}

      %{code: code, at: at} ->
        {counts, failure_label(code), Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")}
    end
  end

  defp blockers(row) do
    d = row.diagnostics

    missing =
      for {key, provider} <- Enum.sort(row.installed[:missing] || %{}),
          do: "Install #{provider} to use #{key}."

    steps = [
      readiness(row),
      reconciliation(d.reconciliation),
      rule_step(d.rules),
      delivery_step(d.deliveries)
    ]

    Enum.reject(steps, &is_nil/1) ++ dependencies(d.dependencies) ++ missing
  end

  defp impact_step(%{inbound_webhooks: %{endpoints: count, pending_events: pending}})
       when count > 0 or pending > 0,
       do:
         "Disabling pauses intake for #{count} inbound endpoints and retires #{pending} pending events."

  defp impact_step(_), do: nil

  defp readiness(%{installed: nil}), do: "Restore the package or disable this binding."

  defp readiness(%{status: {:blocked, reason}}) when reason in [:incompatible, :capabilities],
    do: "Review the new contract and save compatible settings and capabilities."

  defp readiness(%{installed: %{ready: false}}),
    do: "Check the installed version and run outstanding deployment migrations."

  defp readiness(%{status: {:blocked, _}}),
    do: "Check account eligibility and required providers."

  defp readiness(_), do: nil

  defp dependencies(:unavailable), do: ["Refresh to check provider dependencies."]

  defp dependencies(d) do
    Enum.map(d.blocked_by, &"Enable or repair #{&1} first.") ++
      Enum.map(d.needed_by, &"Disable #{&1} first if you want to disable this plugin.")
  end

  defp reconciliation(:degraded),
    do: "Check worker startup and retry health with the deployment administrator."

  defp reconciliation(:pending), do: "Refresh after the next worker reconciliation."

  defp reconciliation(:unavailable),
    do: "Check the live adapter, reconciler and database connection, then refresh."

  defp reconciliation(_), do: nil

  defp rule_step(rows) when is_list(rows) do
    if Enum.any?(rows, &(&1.status != :ready)),
      do:
        "Check providers and review suspended rules. Disable and re-enable stale rules to bind them again."
  end

  defp rule_step(_), do: nil

  defp delivery_step(:unavailable), do: "Check the hook delivery adapter and reporting database."

  defp delivery_step(_), do: nil

  defp failure_label("forbidden"),
    do: "forbidden · If repeated, check the delivery grant and resource permissions."

  defp failure_label("retry"), do: "retry · If retries continue, check provider availability."

  defp failure_label(code),
    do: "#{code} · If repeated, review the handler contract and installed version."

  defp keys(map), do: Enum.sort(Map.keys(map || %{}))
end

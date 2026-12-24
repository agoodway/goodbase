# Account hook rules

Rules run inside Goodbase. Downstream applications can publish host rule choices without creating a plugin package. For trusted Hex plugins, the host binds the reviewed callback module and its ordered capabilities. No user document can name executable code.

## Managing rules

Open **Rules** in the account dashboard at `/dashboard/accounts/:account_slug/plugin-rules`. Choose a trigger and an action, set the conditions and inputs, and preview the rule with synthetic values. Saving creates a disabled rule, which you enable from the list when ready. Disable a rule before editing it in the dashboard. If another manager changes the rule revision while your form is open, reload and review their changes before saving.

## Editor contract

Call `GoodBase.Hooks.RuleEngine` with a live human account scope. Managing rules requires the `hooks:manage_rules` account permission, which Admin and Member roles do not grant by default. Each rule choice also requires every permission in its `configure` list. A manager who loses those choice permissions can still disable and delete the rule, while its summary omits `definition`. Treat that summary as read-only metadata and never reconstruct an editable document from it.

- `catalog(scope)` returns authorized choice descriptors ordered by `hook` and `key`. Each descriptor includes `owner`, `hook`, `hook_kind`, `hook_version`, `writable`, `kind`, `provider`, `key`, `version`, `mode`, `fields`, and `inputs`. Use the finite field IDs as whole keys. Field permissions for predicates, mapping, durable export, and preview are independent. Destination `from` lists the approved field IDs, and `literal: true` permits literal values.
- `editor(scope, id)` returns `{:ok, catalog, rule}` using a single fresh membership lookup. Pass `nil` for a new rule.
- `list(scope)`, `list(scope, hook_key)`, and `fetch(scope, id)` return summaries with `revision`, `enabled`, `status`, and routing fields. Expect `:disabled`, `:ready`, `:inactive`, `:stale_binding`, or `:incompatible`, and treat unavailable lookups as errors. After a plugin generation changes, disable and explicitly re-enable the rule to bind it to the new generation.
- Decode raw JSON with `GoodBase.Hooks.RuleEngine.Compiler.decode/1` before a standard JSON parser can collapse duplicate keys. Call `validate(scope, document)` to get `{:ok, descriptor}` or `{:error, {:invalid, [%{path: path, code: code}]}}`.
- `create(scope, document)` creates a disabled rule at revision 1. Use `replace(scope, id, revision, document)`, `set_enabled(scope, id, revision, boolean)`, and `delete(scope, id, revision)` for updates. The Elixir function `replace/4` can update an enabled rule when its hook, kind, and binding generations stay the same. The new revision takes effect immediately, and pending work from the old revision becomes stale. Only disabled rules can be deleted. Reload on `:stale_revision`. A reserved override or duplicate effect returns `:conflict`. Override and effect keys remain reserved even while an enabled rule is suspended.
- `preview(scope, %{document: document}, sample)` also accepts `id` and `revision` when previewing an edit. The sample map uses projected field IDs. The response contains ordered rule summaries, node results, and plans with redacted keys. A prior unsimulated filter can make later results indeterminate. Authority and domain validation remain unchecked during preview, and preview never runs a transformation or grants access to runtime callbacks.

The [executable loyalty fixture](../../app/apps/goodbase/test/goodbase/hooks/rules/engine_test.exs) uses this document and the synthetic sample `{"order.id": "one", "total": 5000}`.

```json
{
  "format": 1, "priority": 20,
  "hook": "commerce.order.completed", "hook_version": 1,
  "when": {"field":"total","op":"gte","value":5000},
  "then": {
    "kind":"action","provider":"acme.loyalty","key":"award","version":1,
    "inputs":{"order_id":{"field":"order.id"},"points":{"literal":10}}
  }
}
```

## Provider contract

Return the list of approved choices from a trusted host module's `choices/0` callback. Each choice map holds a `GoodBase.Hooks.Handler` under `:handler`, a `:configure` permission list, `:fields`, `:inputs`, and an `execute/3` callback module under `:module` for every kind except `:check`. The handler carries the hook key, hook version, kind, mode, action ID, action provider, action version, and ordered capability identities. Include a capability for every backing plugin, including the hook owner. Use the same action ID for the same effect. Set `independent: true` only for effects that support multiple active instances.

Use atom keys for options inside field and input descriptors. Each field names its hook input key with `:source`. Supported types are `:integer`, `:boolean`, `:string`, `:uuid`, and `:enum` with a finite `:values` list. Presence defaults to required, and nullability defaults to `false`. Integer values and string byte lengths use `:min` and `:max` bounds. Bump the action version whenever fields, constraints, permissions, defaults, or callback semantics change.

Checks deny with the action ID. Filters, contributions, and overrides call `execute(scope, mapped_inputs, data)` and return the standard hook callback result: `{:ok, patch}` for filters, `{:ok, items}` for contributions, or `{:ok, result}` for overrides. Transactional actions require `:permission` and receive `%{rule_id: id}` as their third argument. Propagate every hook failure out of the enclosing `GoodBase.Repo` transaction.

Durable choices require `:permission`, `:resolver`, and `effect: :local_receipt`. The callback module's `grant(context, inputs)` returns `{:ok, {:membership, id}, opaque_ref}`. Register the resolver with `GoodBase.ServiceAccounts`. The resolver must load the live grant and authorize the exact `%{action: id, inputs: inputs}` resource inside the account, serializing revocation with execution. The worker calls `execute(constrained_scope, frozen_inputs, %{event_id: id, effect_key: key, lineage: frames})`. Insert a unique business receipt and mutate local data in that transaction. Return `:ok`, `{:error, :duplicate}`, a permanent `{:error, {:reject, :forbidden}}`, or a retryable error. External IO and deferred work are not supported by this local gate.

## Host setup

Apply migration `20261219090300` before enabling rules. Register source and rule choice modules in `config/user_app.exs`. This example uses the standard local effect policy for both plugins and rules.

```elixir
config :goodbase, GoodBase.Hooks,
  sources: [Shop.CommerceSource],
  rule_providers: [Shop.RuleChoices],
  delivery: {GoodBase.Hooks.DeliveryAdapter, []}
```

A source must include `:rule` in its `consumers` list. At boot, Goodbase builds one immutable choice index and binds it to both dispatch and delivery. Hosts with a prebuilt index may pass `rules: {GoodBase.Hooks.RuleEngine.Adapter, index}` instead of `rule_providers`. When `activation` is omitted, rule boot configuration supplies `{GoodBase.Plugins.Activation, nil}`. An existing `:with_effect` callback continues to guard non-rule jobs, while the rule engine checks the rule revision, plugin generation, and execution grant for rule jobs. A custom delivery transport must enforce equivalent checks.

For a [Hex plugin](plugins.md), expose `choices: [%{"id" => "credit", "hook" => "commerce.order.completed", "version" => 1}]` in its host adapter's `extensions/0`. The matching rule choice names that plugin as its `action_provider` and includes `{"commerce.order.completed", {:plugin, "acme.loyalty"}, "credit"}` in its `capabilities`. The default catalog includes the hook and choice versions in the contract digest. Boot rejects missing capabilities, mismatched declarations, and invalid field projections before replacing the runtime.

Approve the capability for the account, then create and enable the rule. Changes to account rules and plugin bindings take effect at runtime, while adding new callback code requires a deployment. See the [package integration tests](../../app/apps/goodbase/test/goodbase/plugins/package_test.exs) for examples of a filter, a durable credit, a duplicate attempt, and a stale generation.

## Optional Routines actions

If you install the standalone `agoodway/goodbase-plugin-routines` plugin, OTP app `:goodbase_routines`, and admit it via `:extra_plugins`, apply its effect-receipt migration `20261219170301`, register the Routines permissions, and declare your reviewed mappings in `config/user_app.exs`.

```elixir
config :goodbase_routines, GoodBase.Routines.HookActions, mappings: [Shop.Welcome]
```

Follow the [mapping example](https://github.com/agoodway/goodbase-plugin-routines/blob/main/lib/goodbase/routines/hook_actions.ex) for the target, resolver, and retry requirements. Goodbase registers the plugin's rule provider automatically. With no mappings configured, it exposes no actions. When retiring the last choice, keep `mappings: []` until existing rules are disabled, because an explicitly empty provider still checks enabled rules for compatibility. To suppress the rule provider after cleanup, set `config :goodbase, :extra_rule_providers, routines: false`.

## Delivery limits

The durable transport persists the entire event payload. Opt in only sources whose payloads are safe to store in PgFlow. Protect queue access and drain incompatible work before changing contract versions. There is no replay API. Rule lineage rejects cycles, limits nesting depth to four, and allows up to eight child matches per active frame. Keep nested dispatch synchronous and use a stable business key for deduplication, because nested retries can allocate new event IDs. The management API does not expose delivery history and does not guarantee unique contribution keys across handlers.

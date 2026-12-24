# Account hook rules

Rules run inside Goodbase. Downstream applications can publish host choices without a package. For trusted Hex plugins, the host binds the reviewed callback module and capability vector. No user document names executable code.

## Managing rules

Open **Rules** in the account dashboard at
`/dashboard/accounts/:account_slug/plugin-rules`. Choose a trigger and action,
set the conditions and inputs, and preview with synthetic values. Saving
creates a disabled rule. Enable it from the list when ready. Disable a rule
before editing it. If another manager changes the revision while the form is
open, reload and review their changes before saving.

## Editor contract

Use `GoodBase.Hooks.RuleEngine` with a live human account scope. The account permission is `hooks:manage_rules`. Admin and Member have no default grant. Each choice also requires every permission in `configure`. A manager who loses those permissions can still disable and delete a rule. Its summary omits `definition`. Treat this as read-only metadata and never reconstruct an editable document from it.

- `catalog(scope)` returns authorized descriptors ordered by hook and key. Each includes owner, hook, hook_kind, hook_version, writable, kind, provider, key, version, mode, fields and inputs. Use the finite field IDs as whole keys. Permissions for predicates, mapping, durable export and preview are independent. Destination `from` lists the approved field IDs and `literal: true` permits literals.
- `editor(scope, id)` returns `{:ok, catalog, rule}` using one fresh membership lookup. Pass `nil` for a new rule.
- `list(scope)`, `list(scope, hook_key)` and `fetch(scope, id)` return summaries with revision, enabled, status and routing fields. Expect disabled, ready, inactive, stale_binding or incompatible. Treat unavailable lookups as errors. After a plugin generation change, disable and explicitly enable to capture new bindings.
- Decode raw JSON with `RuleEngine.Compiler.decode/1` before a normal JSON parser can collapse duplicate keys. Call `validate(scope, document)` for a descriptor or `{:error, {:invalid, [%{path: path, code: code}]}}`.
- `create(scope, document)` creates a disabled revision 1. Use `replace(scope, id, revision, document)`, `set_enabled(scope, id, revision, boolean)` and `delete(scope, id, revision)`. The Elixir function `replace/4` can update an enabled rule when its hook, kind and binding generations stay the same. The new revision takes effect immediately and pending work from the old revision becomes stale. Only disabled rules can be deleted. Reload on `:stale_revision`. A reserved override or duplicate effect returns `:conflict`. Keys are reserved even while an enabled rule is suspended.
- `preview(scope, %{document: document}, sample)` also accepts `id` and `revision` for an edit. The sample uses projected IDs. The response has ordered rule summaries, node results and plans with redacted keys. A prior unsimulated filter can make subsequent results indeterminate. Authority and domain validation remain unchecked. Preview never executes a transformation or grants access to Runtime.

The [executable loyalty fixture](../../app/apps/goodbase/test/goodbase/hooks/rules/engine_test.exs) uses this document and the synthetic sample `{"order.id":"one","total":5000}`.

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

Return the list of approved choices from a trusted host module’s `choices/0`. Each choice has a `GoodBase.Hooks.Handler` under `handler`, `configure` permission list, `fields`, `inputs` and an `execute/3` module under `module` except for checks. The handler carries the hook key, hook version, kind, mode, action ID, provider, version and ordered capability identities. Include a capability for every plugin, including the hook owner. Use the same action ID for the same effect. Set `independent: true` only for effects that explicitly support multiple instances.

Use atom options in field and input descriptors. A field names its source key with `source`. Types are integer, boolean, string, uuid or enum with finite `values`. Presence defaults to required and nullability defaults to false. Integer and byte length bounds use min and max. Bump the version for changes to fields, constraints, permissions, defaults or meaning.

Checks deny with the action ID. Filters, contributions and overrides call `execute(scope, mapped_inputs, data)` and return the Phase 1 result. Transactional actions require `permission` and receive `%{rule_id: id}` as their third argument. Propagate every hook failure from the enclosing Repo transaction.

Durable choices require `permission`, `resolver` and `effect: :local_receipt`. The module's `grant(context, inputs)` returns `{:ok, {:membership, id}, opaque_ref}`. Register the resolver with Goodbase ServiceAccounts. It must load the live grant and authorize the exact `%{action: id, inputs: inputs}` resource inside the account. Serialize revocation with execution. The worker calls `execute(constrained_scope, frozen_inputs, %{event_id: id, effect_key: key, lineage: frames})`. Insert a unique business receipt and mutate data in that transaction. Return `:ok`, `{:error, :duplicate}`, a permanent `{:error, {:reject, :forbidden}}` or a retryable error. External IO and deferred work are unsupported by this local gate.

## Host setup

Apply migration `20261219090300` before enabling rules. Register source and choice modules in `config/user_app.exs`. This example uses the standard local effect policy for both plugins and rules.

```elixir
config :goodbase, GoodBase.Hooks,
  sources: [Shop.CommerceSource],
  rule_providers: [Shop.RuleChoices],
  delivery: {GoodBase.Hooks.DeliveryAdapter, []}
```

A source must opt into `:rule` in its consumers. The host builds one immutable choice index per boot and binds it to dispatch and delivery. Hosts with a prebuilt index may supply `rules: {GoodBase.Hooks.RuleEngine.Adapter, index}` instead of `rule_providers`. The standard adapter supplies the account activation port when omitted. An existing `:with_effect` callback continues to guard non-rule jobs. The rule engine checks the rule revision, plugin generation and execution grant for rule jobs. A custom delivery transport must provide equivalent checks.

For a [Hex plugin](plugins.md), expose `choices: [%{"id" => "credit", "hook" => "commerce.order.completed", "version" => 1}]` in its host adapter's `extensions/0`. The matching choice names that plugin as its action provider and includes `{"commerce.order.completed", {:plugin, "acme.loyalty"}, "credit"}` in its capabilities. The default catalog includes the hook and choice versions in the contract digest. Boot rejects missing capabilities, mismatched declarations and invalid field projections before replacing the runtime.

Approve the capability for the account, then create and enable the rule. Changes to account rules and bindings take effect at runtime. Adding callback code requires a deployment. See the [package integration tests](../../app/apps/goodbase/test/goodbase/plugins/package_test.exs) for a filter, a durable credit, a duplicate attempt and a stale generation.

## Optional Routines actions

With `goodbase_routines` included, run the umbrella migrations to apply
`20261219170301` for effect receipts. Register the Routines permissions,
then declare the reviewed mappings in `config/user_app.exs`.

```elixir
config :goodbase_routines, GoodBase.Routines.HookActions, mappings: [Shop.Welcome]
```

Follow the [mapping example](https://github.com/agoodway/goodbase-plugin-routines/blob/main/lib/goodbase/routines/hook_actions.ex)
for the target, resolver and retry requirements. Goodbase registers the
provider automatically. With no mappings configured it exposes no actions.
When retiring the last choice, keep `mappings: []` until existing rules have
been disabled. An explicitly empty provider still checks enabled rules for
compatibility. To remove the bridge entirely after cleanup, set
`config :goodbase, :extra_rule_providers, routines: false`.

## Delivery limits

The transport persists the entire event. Only opt in sources whose payload is safe for PgFlow. Protect queue access and drain incompatible work before changing versions. There is no replay. Lineage rejects cycles, limits depth to four and permits up to eight child matches per active frame. Keep nested dispatch synchronous and use a stable business key for deduplication. Nested retries can allocate new event IDs. The management API does not expose delivery history or guarantee unique contribution keys across handlers.

# Metering a provider

A paid operation represents one outbound provider request. For example, a translation service might charge per input byte with a fixed output bound included. Only use that model when the provider contract guarantees those pricing semantics. An explicitly free local dictionary can call `Dictionary.translate(text)` directly without opening a Spending execution. A paid dispatch that returns definitive proof of no charge still consumes one call.

## Example adapter

Your product supplies the `Jobs` and `Transport` modules. `Jobs` validates the current account, principal, persisted job ownership, status, and permissions on every authorization check. Keep all provider I/O outside `authorize/2` and `bound/2`. Build the final wire body on the server from the authorized job and persist it in product storage so retries can replay the exact request.

```elixir
defmodule MyApp.Translation do
  @behaviour GoodBase.Spending.Adapter
  alias MyApp.{Jobs, Transport}

  @impl true
  def authorize(scope, origin), do: Jobs.authorize_translation(scope, origin)

  @impl true
  def bound(body, %{tools: []}) when is_binary(body),
    do: {:ok, %{"bytes" => byte_size(body)}}
  def bound(_, _), do: {:error, :unpriced}

  @impl true
  def send_once(body, limits, id) do
    if byte_size(body) <= limits.maximum["bytes"] do
      Transport.post_once(body, reference: id, timeout_ms: limits.timeout * 1000,
        retry: false, redirect: false)
    else
      {:unknown, nil}
    end
  end

  @impl true
  def lookup(id), do: Transport.lookup_by_reference(id)
end
```

`Transport` must send the exact request bytes without splitting, retrying, or falling back to another endpoint. It must authenticate responses and correlate them to the configured provider project and call UUID. Return `{:confirmed, outcome, %{"bytes" => actual}, provider_receipt_id}` only when you have complete provider usage and a unique provider receipt ID; the `outcome` may still represent a domain error. Return `{:unbilled, provider_receipt_id}` only with definitive proof of no charge. Return `{:unknown, nil}` on a timeout, HTTP 5xx, lost response, or missing or inconsistent evidence. Never substitute the local call UUID for provider evidence. The optional `lookup/1` callback uses the same return contract and must never start new work.

## Server registration

At runtime, merge operation maps with `GoodBase.Spending.Operation.merge!/1` before configuring the registry. Use an HMAC secret of at least 32 bytes, keep it stable, and keep it separate from provider transport credentials. Example prices use integer USD nanodollars and validity windows use Unix seconds.

```elixir
alias GoodBase.Spending
op = %{
  adapter: MyApp.Translation, category: "translation", permission: "jobs:translate",
  authority: nil, provider: "vendor", project: "primary", sku: "standard",
  version: "v1", rule: nil, timeout: 30,
  policy: %{classification: "public", redaction: "strict", tools: []},
  maximum: %{"bytes" => 4096}, price_ceiling: 409_600,
  lifetime: %{"money" => 819_200, "calls" => 2},
  lines: %{"bytes" => %{"rate" => 100, "block" => 1, "minimum" => 0, "increment" => 1}},
  starts: 1_798_761_600, ends: 1_830_297_600,
  secret: System.fetch_env!("TRANSLATION_HMAC_SECRET")
}

config :goodbase, Spending,
  categories: ["translation"],
  operations: Spending.Operation.merge!([%{"translate.v1" => op}]),
  covered_account_ids: [System.fetch_env!("CANARY_ACCOUNT_ID")],
  enabled: true
```

Register the product permission and provision reviewed limits with `Spending.set_policy(admin, target, revision, limits, reason)` for `installation`, `account/<account>`, `principal/<user>`, `operation/<account>/translate.v1`, `provider/vendor`, and `sku/standard`. An operation with a non-nil `rule` also requires `rule/<account>/<rule>`. Read the current revision before updating a control. Configure monthly total and category limits for accounts as described in [Spending](spending.md). A covered account must reject any unclassified provider before selecting a transport. Require an explicit sponsor for accountless paid work, and never let a caller choose the payer or free mode.

Register a separate operation in the same category for delegated service work. Define a narrow service permission and execution authority, persist a scoped grant with an expiry, and require an active service account with a finite daily cap. Load the service execution scope with `GoodBase.Authorization.load_execution_scope/3` and pass the registered authority module to `GoodBase.Spending.open/4`.

## Dispatch and recovery

```elixir
with {:ok, execution} <- GoodBase.Spending.open(scope, "translate.v1", job.id) do
  GoodBase.Spending.call(scope, execution, "translate:0", job.encoded_body)
end
```

Always call `GoodBase.Spending.call/4` outside database transactions. Keep credentials and callbacks out of the hashed request input. Persist domain outcomes by durable effect key before advancing your workflow. On redelivery, pass the same origin UUID and effect key. If Spending returns an existing receipt without stored output in your product tables, recover or route the job for review instead of dispatching again. An uncertain call keeps its exposure until reconciliation settles it. Never dispatch a new provider call just because output is missing; use a new durable ordinal only for a separately authorized retry. When you change an operation's contract, register a new versioned name and keep the old registration, lookup adapter, and secret configured until reconciliation completes. Test your adapter against a recording transport using `GoodBase.SpendingConformance.assert_ambiguous/2` and `GoodBase.SpendingConformance.assert_attempt/4` or equivalent local assertions.

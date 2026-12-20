# Metering a provider

A paid operation represents one outbound request. For example, a translation
service might charge per input byte with a fixed output bound included. Only
use this example with a contract that guarantees those semantics. An explicitly
free local dictionary can simply call `Dictionary.translate(text)` without
opening a ledger execution. A paid dispatch with definitive proof of no charge
still consumes one call.

## Example adapter

The product supplies Jobs and Transport. Jobs checks the current account,
principal, persisted job ownership, status and permissions on each authorization.
Keep all provider IO outside these checks. Build the final wire body on the
server from the authorized job and persist it in product storage for replay.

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

Transport sends exactly those bytes with no splitting, retries or fallback.
It authenticates and correlates responses to the provider project and call.
Return `{:confirmed, outcome, %{"bytes" => actual}, provider_receipt_id}`
only with complete provider usage and a unique provider receipt ID. The outcome
may be a domain error. Return `{:unbilled, provider_receipt_id}` only with
definitive proof. Return `{:unknown, nil}` on timeout, 5xx, lost response or
missing or inconsistent evidence. Never substitute the local UUID for evidence.
Optional lookup uses the same result contract and cannot initiate new work.

## Server registration

At runtime merge operation maps before setting the registry. Keep the HMAC
secret stable and separate from transport credentials. Example amounts use
integer USD nanodollars and times use Unix seconds.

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

Register the product permission and provision reviewed limits using
`Spending.set_policy(admin, target, revision, limits, reason)` for
`installation`, `account/<account>`, `principal/<user>`,
`operation/<account>/translate.v1`, `provider/vendor` and `sku/standard`.
A rule also requires `rule/<account>/<rule>`. Check the current revision
before updating. Configure account monthly total and category limits as
described in [Spending](spending.md). A covered account must refuse any
unclassified provider before selection. Require an explicit sponsor for
accountless paid work. Never let a caller select the payer or free mode.

Use a separate operation with the same category for delegated service work.
Register a narrow service permission and authority, persist a scoped grant
with expiry, and require an active service account with a finite daily cap.
Load its scope with `GoodBase.Authorization.load_execution_scope/3` and pass
the registered authority to `Spending.open/4`.

## Dispatch and recovery

```elixir
with {:ok, execution} <- GoodBase.Spending.open(scope, "translate.v1", job.id) do
  GoodBase.Spending.call(scope, execution, "translate:0", job.encoded_body)
end
```

Run outside transactions. Keep credentials and callbacks out of hashed input.
Save outcomes by durable effect before advancing. Repeat the same origin and
effect on redelivery. An existing receipt without output requires recovery
or review. An uncertain call retains exposure until reconciliation. Never
redispatch based on missing output. Use a fresh durable ordinal only for a
separately authorized attempt. Version changed operation identities and retain
old registrations, lookup and secrets through reconciliation. Test with a
recording transport using `GoodBase.SpendingConformance.assert_ambiguous/2`
and `assert_attempt/4` or equivalent local assertions.

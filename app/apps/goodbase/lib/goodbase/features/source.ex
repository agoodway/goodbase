defmodule GoodBase.Features.Source do
  @moduledoc """
  Declares one feature: the units it offers and what must be true after each
  outcome. A unit is one thing the product does for someone, through a page,
  an API route or a job:

      defmodule MyApp.Features.Orders do
        @behaviour GoodBase.Features.Source

        @impl true
        def feature do
          %{
            id: "orders",
            units: [
              %{
                id: "orders.checkout",
                name: "Place an order",
                operations: ["orders.checkout"],
                routes: ["/dashboard/accounts/:account_slug/checkout"],
                outcomes: %{
                  success: "the order belongs to the account",
                  rejected: "the account's orders are unchanged"
                }
              }
            ]
          }
        end
      end

  Register a source under its OTP app:

      config :goodbase, :extra_feature_sources, my_app: MyApp.Features.Orders

  A value may also be a list of sources. A plugin registers
  `%{kind: :feature_source, key: "orders", capability: nil, options: %{module: MyApp.Features.Orders}}`.

  Operations name the `GoodBase.Instrumentation.operation/4` calls inside the
  unit, first the one the unit's tests check. `"orders.checkout"` means
  revision 1; `{"orders.checkout", 2}` declares a later revision.
  `routes` is optional. Outcomes are the ones a caller can cause:
  `success`, `accepted`, `invalid`, `rejected` and `cancelled`. Faults
  (`failed`, `unknown`, `exception`) are never declared.

  `entrypoints` is optional. It names the page events that run the unit, each
  a LiveView or component module and an event, such as
  `entrypoints: [{MyAppWeb.CheckoutLive, "place"}]`. Name the event that runs
  the operation, such as `save`, and leave out others, such as `validate`.
  Each page event belongs to one unit. GoodBase Runtime uses them when a
  policy captures the unit, so the policy needs no alias for it. A host
  without `entrypoints` support rejects the key, so a plugin that supports
  older hosts leaves it out and documents an alias instead.

  `feature/0` must not depend on running processes.
  """

  @type outcome :: :success | :accepted | :invalid | :rejected | :cancelled
  @type operation :: String.t() | {String.t(), pos_integer()}
  @typedoc "A LiveView or component module and the event that runs a unit."
  @type entrypoint :: {module(), String.t()}
  @type unit :: %{
          required(:id) => String.t(),
          required(:name) => String.t(),
          required(:operations) => [operation(), ...],
          optional(:routes) => [String.t()],
          required(:outcomes) => %{optional(outcome()) => String.t()},
          optional(:entrypoints) => [entrypoint()]
        }
  @type feature :: %{id: String.t(), units: [unit()]}

  @doc "Returns this source's feature and its units."
  @callback feature() :: feature()
end

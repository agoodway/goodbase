defmodule GoodBase.Webhooks.Source do
  @moduledoc """
  Behaviour for a group of related webhook event types.

  A source's type names must start with `"<key>:"`. A user app lists its
  sources in `config :goodbase_webhooks, GoodBase.Webhooks, sources: [...]`.
  Endpoints subscribe to a type by name, or to every type of a source with
  `"<key>:*"`.
  """

  alias GoodBase.Webhooks.EventType

  @doc "Short identifier used as the prefix of every type name, e.g. `\"orders\"`."
  @callback key() :: String.t()

  @doc "Human-readable group heading in the event type picker."
  @callback name() :: String.t()

  @doc "The event types this source declares."
  @callback types() :: [EventType.t()]
end

defmodule GoodBase.Hooks.Definition do
  @moduledoc "Public, closed data contract owned by a source."

  defstruct key: nil,
            version: nil,
            kind: nil,
            scope: nil,
            input: nil,
            output: nil,
            description: nil,
            source: nil,
            consumers: [:host],
            writable: [],
            delivery: [],
            observation: :none

  @type field_type :: :string | :integer | :boolean | {:nullable, field_type()}

  @type schema :: %{optional(String.t()) => field_type()}

  @type t :: %__MODULE__{
          key: String.t(),
          version: pos_integer(),
          kind: :check | :filter | :contribute | :resolve | :action | :emit,
          scope: :account | :installation,
          input: schema(),
          output: schema() | nil,
          description: String.t() | nil,
          source: String.t() | nil,
          consumers: [:host | :plugin | :rule],
          writable: [String.t()],
          delivery: [:live | :durable],
          observation: :none | :account
        }
end

defmodule GoodBase.Hooks.Handler do
  @moduledoc "Static callback registration. The catalog stamps provider and index. Rule templates declare backing capability identities in binding order and their action provider and version."

  @type owner :: :host | {:plugin, String.t()} | {:rule, Ecto.UUID.t()} | :audience

  @type identity :: {String.t(), owner(), String.t()}

  defstruct id: nil,
            key: nil,
            version: nil,
            kind: nil,
            callback: nil,
            provider: nil,
            index: nil,
            priority: 100,
            owner: :host,
            mode: :sync,
            capabilities: [],
            action_provider: :host,
            action_version: 1,
            legacy: []

  @type t :: %__MODULE__{
          id: String.t(),
          key: String.t(),
          version: pos_integer(),
          kind: :check | :filter | :contribute | :resolve | :action | :emit,
          callback: module(),
          provider: module() | nil,
          index: non_neg_integer() | nil,
          priority: integer(),
          owner: GoodBase.Hooks.Handler.owner(),
          mode: :sync | :override | :live | :durable,
          capabilities: [GoodBase.Hooks.Handler.identity()],
          action_provider: :host | String.t(),
          action_version: pos_integer(),
          legacy: [{module(), atom()}]
        }
end

defmodule GoodBase.Hooks.Binding do
  @moduledoc "Account activation pinned to one opaque generation."

  defstruct account_id: nil, plugin_id: nil, generation: nil

  @type t :: %__MODULE__{account_id: Ecto.UUID.t(), plugin_id: String.t(), generation: String.t()}
end

defmodule GoodBase.Hooks.Rule do
  @moduledoc "Pinned selection of a static action. Bindings correspond positionally to capabilities."

  defstruct id: nil,
            account_id: nil,
            revision: nil,
            priority: nil,
            action_id: nil,
            provider: :host,
            version: 1,
            bindings: [],
            capabilities: [],
            inputs: %{},
            grant: nil,
            lineage: []

  @type t :: %__MODULE__{
          id: String.t(),
          account_id: Ecto.UUID.t(),
          revision: pos_integer(),
          priority: integer(),
          action_id: String.t(),
          provider: :host | String.t(),
          version: pos_integer(),
          bindings: [GoodBase.Hooks.Binding.t()],
          capabilities: [GoodBase.Hooks.Handler.identity()],
          inputs: map(),
          grant: term(),
          lineage: list()
        }
end

defmodule GoodBase.Hooks.Invocation do
  @moduledoc "Trusted caller context and selected identity, assembled only by the dispatcher."

  defstruct context: nil,
            key: nil,
            version: nil,
            kind: nil,
            owner: nil,
            handler_id: nil,
            binding: nil,
            rule: nil

  @type t :: %__MODULE__{
          context: GoodBase.Hooks.Context.t(),
          key: String.t(),
          version: pos_integer(),
          kind: :check | :filter | :contribute | :resolve | :action | :emit,
          owner: GoodBase.Hooks.Handler.owner(),
          handler_id: String.t(),
          binding: GoodBase.Hooks.Binding.t() | nil,
          rule: GoodBase.Hooks.Rule.t() | nil
        }
end

defmodule GoodBase.Hooks.Event do
  @moduledoc "Validated observation shared by every target of one emit."

  defstruct id: nil,
            key: nil,
            version: nil,
            account_id: nil,
            correlation_id: nil,
            occurred_at: nil,
            data: nil

  @type t :: %__MODULE__{
          id: String.t(),
          key: String.t(),
          version: pos_integer(),
          account_id: Ecto.UUID.t(),
          correlation_id: String.t() | nil,
          occurred_at: DateTime.t(),
          data: map()
        }
end

defmodule GoodBase.Hooks.Target do
  @moduledoc "Stable delivery address. The internal audience has no callback."

  defstruct owner: nil, handler_id: nil, mode: nil, binding: nil, rule: nil

  @type t :: %__MODULE__{
          owner: GoodBase.Hooks.Handler.owner(),
          handler_id: String.t(),
          mode: :sync | :override | :live | :durable,
          binding: GoodBase.Hooks.Binding.t() | nil,
          rule: GoodBase.Hooks.Rule.t() | nil
        }
end

defmodule GoodBase.Hooks.Error do
  @moduledoc "Dispatch failure. Reasons are opaque domain values and must stay out of diagnostics."

  defstruct code: nil, key: nil, handler_id: nil, reason: nil

  @type t :: %__MODULE__{
          code:
            :unknown_hook
            | :wrong_kind
            | :invalid_context
            | :invalid_input
            | :transaction_required
            | :selection_failed
            | :stale_binding
            | :ambiguous_override
            | :rejected
            | :invalid_return
            | :staging_failed,
          key: String.t(),
          handler_id: String.t() | nil,
          reason: term()
        }
end

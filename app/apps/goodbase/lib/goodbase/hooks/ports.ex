defmodule GoodBase.Hooks.Source do
  @moduledoc "Declares all public hooks before any provider is read."
  @callback hooks() :: [GoodBase.Hooks.Definition.t()]
end

defmodule GoodBase.Hooks.Provider do
  @moduledoc "Registers host handlers in declaration order."
  @callback handlers() :: [GoodBase.Hooks.Handler.t()]
end

defmodule GoodBase.Hooks.Callback do
  @moduledoc "Runs in the caller. Only transactional actions may write."
  @callback call(GoodBase.Hooks.Invocation.t(), map()) ::
              :ok | {:ok, map() | [map()]} | {:error, term()}
end

defmodule GoodBase.Hooks.Observer do
  @moduledoc "Receives a revalidated event and address after commit."
  @callback handle(GoodBase.Hooks.Event.t(), GoodBase.Hooks.Target.t()) :: :ok | {:error, term()}
end

defmodule GoodBase.Hooks.Admission do
  @moduledoc "Normalizes trusted packages against sorted public definitions."
  @callback handlers([GoodBase.Hooks.Definition.t()], term()) :: [GoodBase.Hooks.Handler.t()]
end

defmodule GoodBase.Hooks.Activation do
  @moduledoc "Selects enabled candidates and verifies exact generations for capability identities."
  @callback select(Ecto.UUID.t(), [map()], term()) ::
              {:ok, [{{String.t(), tuple(), String.t()}, GoodBase.Hooks.Binding.t()}]}
              | {:error, term()}
  @callback current?(GoodBase.Hooks.Binding.t(), tuple(), term()) :: boolean() | {:error, term()}
end

defmodule GoodBase.Hooks.Delivery do
  @moduledoc "Stages one plan. Optional pure candidates returns installed identities for a definition."
  @callback stage(GoodBase.Hooks.Event.t(), [GoodBase.Hooks.Target.t()], term()) ::
              :ok | {:error, term()}
  @callback candidates(GoodBase.Hooks.Definition.t(), term()) :: [tuple()]
  @optional_callbacks candidates: 2
end

defmodule GoodBase.Hooks.Rules do
  @moduledoc "Templates indexed by {key, action_id} are the allowlist. Select unconditional overrides only. Evaluate filter predicates in call/2 at their ordered turn."
  @callback actions(term()) :: %{{String.t(), String.t()} => GoodBase.Hooks.Handler.t()}
  @callback select(GoodBase.Hooks.Context.t(), GoodBase.Hooks.Definition.t(), map(), term()) ::
              {:ok, [GoodBase.Hooks.Rule.t()]} | {:error, term()}
  @callback current?(GoodBase.Hooks.Rule.t(), term()) :: boolean() | {:error, term()}
end

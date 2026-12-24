defmodule GoodBase.Setup.Provider do
  @moduledoc """
  Contributes a setup checklist to `GoodBase.Setup`.

  Register with `config :goodbase, :setup_providers, key: Module`. Checks only
  read; changes happen in `c:run/3`, which a superadmin triggers.
  """

  @doc "Human-readable provider name."
  @callback label() :: String.t()

  @doc """
  Reads state directly and returns the checklist. Takes no scope so deploys can
  run it. With `remote: false`, skips remote calls and returns those steps as
  `:unknown`.
  """
  @callback steps(opts :: keyword()) :: [GoodBase.Setup.Step.t()]

  @doc "Performs one `:auto` step as the given superadmin."
  @callback run(GoodBase.Accounts.Scope.t(), step_id :: String.t(), params :: map()) ::
              :ok | {:error, term()}
end

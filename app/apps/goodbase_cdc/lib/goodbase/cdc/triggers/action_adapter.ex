defmodule GoodBase.CDC.Triggers.ActionAdapter do
  @moduledoc """
  Product boundary for synchronous Jido actions. Validate the action schema and
  declared writes at boot. Build a bounded, redacted request locally if paid.
  Run only local transactional effects, with Jido retries disabled. Recover a
  previously confirmed result by call ID or return :investigate.
  """
  @type context :: %{
          scope: GoodBase.Accounts.Scope.t(),
          execution_id: String.t(),
          effect_key: String.t(),
          max_retries: 0,
          payment: :unpaid | {:confirmed, String.t(), term()} | {:existing, String.t()}
        }
  @callback validate(module(), map(), [String.t()]) :: :ok | {:error, term()}
  @callback request(module(), map(), context()) :: {:ok, term()} | :denied | :retry
  @callback run(module(), map(), context()) ::
              :ok | {:ok, Ecto.UUID.t()} | :denied | :stale | :retry | :investigate
  @optional_callbacks request: 3
end

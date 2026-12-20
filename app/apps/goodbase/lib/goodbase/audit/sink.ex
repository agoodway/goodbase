defmodule GoodBase.Audit.Sink do
  @moduledoc "Synchronous sinks participate in the caller's transaction. Async sinks run in PgFlow."
  @callback enabled?() :: boolean()
  @callback mode() :: :sync | :async
  @callback deliver(map()) :: :ok | {:error, term()}
end

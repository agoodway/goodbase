defmodule GoodBase.Deploy.Adapter do
  @moduledoc """
  Provider interface. See README for release, observation and retry contracts.
  """
  @callback prepare(map()) :: {:ok, map()} | {:error, term()}
  @callback preflight(map(), map()) :: :ok | {:error, term()}
  @callback migration_mode() :: :provider | :explicit
  @callback run(map(), map(), :migrate | :postdeploy) :: :ok | {:error, term()}
  @callback rollout(map(), map()) :: :ok | {:error, term()}
  @callback await_ready(map(), map()) :: :ok | {:error, term()}
  @callback status(map()) :: {:ok, map()} | {:error, term()}
end

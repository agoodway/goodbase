defmodule GoodBase.Observability do
  @moduledoc """
  Node supervisor for the installation's optional observability runtime. It
  records the operations `GoodBase.Features.observed/0` lists. `:goodbase`
  publishes that catalog when it starts, before any plugin runtime, so the
  collector always allocates rows for the published catalog.
  """
  use Supervisor

  require Logger
  alias GoodBase.Observability.{Metrics, Repo, Storage, Summary}

  @doc "Returns observed invitation outcomes and coverage for a current superadmin."
  @spec summary(term(), keyword()) :: {:ok, map()} | {:error, atom()}
  defdelegate summary(scope, opts), to: Summary, as: :run

  @doc "Starts without waiting for metrics storage."
  @spec start_link(map()) :: Supervisor.on_start()
  def start_link(context), do: Supervisor.start_link(__MODULE__, context, name: __MODULE__)

  @impl true
  def init(_context) do
    opts = Application.get_env(:goodbase_observability, __MODULE__, [])
    enabled = opts[:enabled] == true and GoodBaseWeb.Telemetry.enabled?()
    metrics = if enabled, do: [Metrics], else: []
    Supervisor.init(metrics ++ storage_children(enabled), strategy: :one_for_one)
  end

  defp storage_children(enabled) do
    case Storage.resolve() do
      {:ok, target} ->
        storage = {Storage, {target, enabled}}

        case target.mode do
          :shared -> [storage]
          mode -> [{Repo, Repo.runtime_options(mode)}, storage]
        end

      {:error, _} ->
        if enabled,
          do:
            Logger.warning(
              "Observability storage disabled: invalid or missing target configuration"
            )

        []
    end
  end
end

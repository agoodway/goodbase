defmodule GoodBase.Payments.SeatSyncJob do
  @moduledoc """
  PgFlow job that synchronizes an account's active seat count to Stripe via
  `GoodBase.Payments.Seats.sync_account/2`.
  """
  use PgFlow.Job

  alias GoodBase.Payments.Seats
  alias GoodBase.PgFlow.Telemetry, as: JobTelemetry

  @job queue: :payments_seat_sync, max_attempts: 5, base_delay: 2, timeout: 60

  perform do
    fn %{"account_id" => account_id}, ctx ->
      JobTelemetry.perform(__MODULE__, ctx, fn -> run(account_id) end)
    end
  end

  @doc "Runs seat synchronization for `account_id`."
  @spec run(String.t(), keyword()) :: {:ok, term()} | {:error, term()}
  def run(account_id, opts \\ []) when is_binary(account_id) do
    Seats.sync_account(account_id, opts)
  end
end

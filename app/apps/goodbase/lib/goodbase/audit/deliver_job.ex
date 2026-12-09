defmodule GoodBase.Audit.DeliverJob do
  @moduledoc """
  Sends one audit log entry (`%{"entry" => entry}`) to GoodAudit, enqueued by
  `GoodBase.Audit.log/4` in the caller's transaction, so it only runs once the
  change has committed. The logic is `run/1` (PgFlow is not started in test,
  so tests call it directly).

  Any failure raises so PgFlow retries: an outage, a rejected key or a
  rejected entry. Ten attempts with exponential backoff from 30 seconds span
  about eight hours; after that the run stays failed in PgFlow with the error.
  """
  use PgFlow.Job

  alias GoodBase.Audit

  @job queue: :audit_deliver, max_attempts: 10, base_delay: 30, timeout: 60

  perform do
    fn input, _ctx -> run(input) end
  end

  @doc "Sends `input`'s entry. Returns GoodAudit's id for it, or raises to be retried."
  @spec run(map()) :: map()
  def run(%{"entry" => entry}) do
    case Audit.deliver(entry) do
      {:ok, id} ->
        %{"id" => id}

      {:error, %{status: status, body: body}} ->
        raise "audit log entry not delivered: HTTP #{status} #{inspect(body)}"

      {:error, reason} ->
        raise "audit log entry not delivered: #{inspect(reason)}"
    end
  end
end

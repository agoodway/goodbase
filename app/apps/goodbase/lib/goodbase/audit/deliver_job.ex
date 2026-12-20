defmodule GoodBase.Audit.DeliverJob do
  @moduledoc """
  Delivers one entry to its configured asynchronous sink after commit.
  Legacy payloads without a sink still target GoodAudit. PgFlow is not
  started in tests, which call `run/1` directly.

  Any failure raises so PgFlow retries: an outage, a rejected key or a
  rejected entry. Ten attempts with exponential backoff from 30 seconds span
  about eight hours; after that the run stays failed in PgFlow with the error.
  """
  use PgFlow.Job

  alias GoodBase.Audit
  alias GoodBase.Audit.Sinks.{GoodAudit, Multi}

  @job queue: :audit_deliver, max_attempts: 10, base_delay: 30, timeout: 60

  perform do
    fn input, _ctx -> run(input) end
  end

  @doc "Delivers the entry, preserving GoodAudit IDs. Errors raise for retry."
  @spec run(map()) :: map()
  def run(%{"entry" => entry, "sink" => name}) do
    case Enum.find(Multi.sinks(), &(Atom.to_string(&1) == name and &1.mode() == :async)) do
      nil ->
        raise ArgumentError, "unregistered audit sink"

      GoodAudit ->
        deliver_cloud(entry)

      sink ->
        case sink.deliver(entry) do
          :ok -> %{}
          {:error, _} -> raise "audit log entry not delivered to #{inspect(sink)}"
        end
    end
  end

  def run(%{"entry" => entry}), do: deliver_cloud(entry)

  defp deliver_cloud(entry) do
    case Audit.deliver(entry) do
      {:ok, id} ->
        %{"id" => id}

      {:error, %{status: status}} ->
        raise "audit log entry not delivered: HTTP #{status}"

      {:error, _reason} ->
        raise "audit log entry not delivered"
    end
  end
end

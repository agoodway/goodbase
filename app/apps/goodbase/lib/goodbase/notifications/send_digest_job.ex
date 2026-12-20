defmodule GoodBase.Notifications.SendDigestJob do
  @moduledoc """
  Sends one occurrence of a digest schedule
  (`%{"schedule_id", "occurrence", "cutoff"}`), enqueued by
  `GoodBase.Notifications.DigestJob`, through
  `GoodBase.Notifications.Digest.send_occurrence/1`. The logic is `run/1`
  (PgFlow is not started in test, so tests call it directly). A send held by
  another job (`:busy`) raises so PgFlow retries it.
  """
  use PgFlow.Job

  alias GoodBase.Notifications.Digest

  @job queue: :notification_digest_send, max_attempts: 3, base_delay: 60, timeout: 120

  perform do
    fn input, _ctx -> run(input) end
  end

  @doc "Sends `input`'s occurrence. Returns its outcome, or raises to be retried."
  @spec run(map()) :: map()
  def run(input) do
    case Digest.send_occurrence(input) do
      {:ok, :busy} -> raise "digest occurrence busy: another send holds it"
      {:ok, outcome} -> %{"outcome" => Atom.to_string(outcome)}
    end
  end
end

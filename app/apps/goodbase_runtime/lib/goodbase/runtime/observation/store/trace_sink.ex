defmodule GoodBase.Runtime.Observation.Store.TraceSink do
  @moduledoc """
  Optional trusted SINK callbacks. Admission validates a reserved credit and
  the exact projected point. The writer calls fence immediately before append
  to consume that credit once, checking epoch, lease, deduplication and seal.
  Both checks must be local and nonblocking. Acknowledge publishes the result
  without calling back into the writer. SINK reconciles missed notifications.
  """

  alias GoodBase.Runtime.Observation.{Event, Lease}

  @callback admit(reference(), Event.t()) :: :ok | {:error, :fenced}
  @callback fence(reference(), Event.t(), non_neg_integer()) :: :ok | {:error, :fenced}
  @callback acknowledge(reference(), {:ok, Lease.ack()} | {:error, :fenced | :recorder_restarted}) ::
              :ok

  @doc """
  Checks the credit against the projected row before staging.
  Returns `{:error, :fenced}` if the sink is absent, fails or refuses admission.
  """
  def admit(nil, _, _), do: {:error, :fenced}

  def admit(sink, credit, row) do
    if sink.admit(credit, row) == :ok, do: :ok, else: {:error, :fenced}
  catch
    _, _ -> {:error, :fenced}
  end

  @doc """
  Asks the sink to consume the credit immediately before commit.
  The writer may append the row only on `:ok`.
  """
  def fence(nil, _, _, _), do: {:error, :fenced}

  def fence(sink, credit, row, now) do
    if sink.fence(credit, row, now) == :ok, do: :ok, else: {:error, :fenced}
  catch
    _, _ -> {:error, :fenced}
  end

  @doc """
  Sends the sink the committed event identifiers and sequences or the write error.
  Callback failures leave the writer running.
  """
  def acknowledge(sink, credit, result) do
    sink.acknowledge(credit, ack(result))
  catch
    _, _ -> :ok
  end

  defp ack({:ok, %{payload: payload}}) do
    {:ok,
     %{
       trace_seq: payload["attrs"]["trace_seq"],
       seq: payload["seq"],
       event_id: payload["event_id"],
       span_id: payload["span_id"]
     }}
  end

  defp ack(error), do: error
end

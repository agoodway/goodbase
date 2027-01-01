defmodule GoodBase.Runtime.Production.Collector.Operation do
  @moduledoc """
  Pairs a captured unit's operation with the page event that runs it. The
  state lives only in the callback's process-local frame. It holds the
  membership until the callback finishes, because Instrumentation compares
  identities without exposing them.

  A second eligible start or a repeated terminal is ambiguous for the rest of
  the callback. An operation attributed to anyone else withdraws the evidence.
  """

  alias GoodBase.Features.Catalog
  alias GoodBase.Instrumentation
  alias GoodBase.Runtime.Production.OperationDetail

  @outcomes Instrumentation.outcomes()

  @type membership :: {Ecto.UUID.t(), Ecto.UUID.t(), Ecto.UUID.t()}
  @type t :: %{
          name: String.t(),
          revision: pos_integer(),
          membership: membership(),
          state: :idle | :incomplete | :ambiguous | {:running | :complete, String.t(), map()}
        }

  @doc "Arm a callback for its unit's operation."
  @spec arm(Catalog.key(), membership()) :: t()
  def arm({name, revision}, membership),
    do: %{name: name, revision: revision, membership: membership, state: :idle}

  @doc "Advance an armed callback. Nil withdraws its evidence until the next callback."
  @spec observe(t(), atom(), term(), term()) :: t() | nil
  def observe(%{name: name} = operation, :start, _, %{name: name} = metadata) do
    cond do
      not authorized?(operation, metadata) -> nil
      not supported?(operation, metadata) -> operation
      operation.state == :idle -> %{operation | state: {:running, metadata.operation_id, %{}}}
      true -> %{operation | state: :ambiguous}
    end
  end

  def observe(
        %{name: name, state: {state, id, _}} = operation,
        phase,
        measurements,
        %{name: name, operation_id: id} = metadata
      )
      when phase in [:stop, :exception] do
    cond do
      not authorized?(operation, metadata) -> nil
      state == :complete -> %{operation | state: :ambiguous}
      true -> %{operation | state: complete(operation, phase, measurements, metadata)}
    end
  end

  def observe(operation, _, _, _), do: operation

  @doc "The private supplement for the authenticated root terminal, without the membership."
  @spec supplement(t() | nil, non_neg_integer()) :: map() | nil
  def supplement(nil, _), do: nil

  def supplement(%{state: {:complete, _, %{"duration_us" => us} = result}}, handler_us)
      when us <= handler_us + 1, do: result

  def supplement(%{state: :ambiguous}, _), do: %{"status" => "ambiguous"}
  def supplement(_, _), do: %{"status" => "incomplete"}

  defp authorized?(%{membership: {account, user, member}}, %{
         operation_id: id,
         impersonating?: false
       }),
       do: Instrumentation.current_scope_matches?(id, account, user, member)

  defp authorized?(_, _), do: false

  defp supported?(%{revision: revision}, %{version: 1, revision: revision, build_id: build}),
    do: OperationDetail.build?(build) and build == Instrumentation.build_id()

  defp supported?(_, _), do: false

  defp complete(operation, phase, %{duration: duration}, %{outcome: outcome} = metadata)
       when is_integer(duration) and duration >= 0 do
    if supported?(operation, metadata) and outcome?(phase, outcome) do
      {:complete, metadata.operation_id,
       %{
         "status" => "complete",
         "name" => operation.name,
         "revision" => operation.revision,
         "build_id" => metadata.build_id,
         "duration_us" => System.convert_time_unit(duration, :native, :microsecond),
         "outcome" => Atom.to_string(outcome),
         "completed_at" => DateTime.to_iso8601(DateTime.utc_now())
       }}
    else
      :incomplete
    end
  end

  defp complete(_, _, _, _), do: :incomplete

  defp outcome?(:stop, outcome), do: outcome in @outcomes
  defp outcome?(:exception, outcome), do: outcome == :exception
end

defmodule GoodBase.Runtime.Production.OperationDetail do
  @moduledoc """
  Closed evidence of one measured operation. The collector verifies the local
  build; readers also accept historical builds and operations the catalog no
  longer declares, without consulting the running binary.
  """

  alias GoodBase.Instrumentation
  alias GoodBase.Runtime.Observation.{Event, Schema}

  @outcomes Enum.map(Instrumentation.outcomes() ++ [:exception], &Atom.to_string/1)

  @doc "Every outcome that an example can have."
  @spec outcomes() :: [String.t()]
  def outcomes, do: @outcomes

  @doc "Checks the case-sensitive core build label, excluding the missing-build sentinel."
  @spec build?(term()) :: boolean()
  def build?(id) when is_binary(id) and byte_size(id) in 1..128 and id != "unknown",
    do: build_chars?(id)

  def build?(_), do: false

  defp build_chars?(<<c, rest::binary>>)
       when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c in ~c"_.:@+-",
       do: build_chars?(rest)

  defp build_chars?(rest), do: rest == <<>>

  @doc "Validate the entire private summary against its enclosing callback."
  @spec valid?(term(), term()) :: boolean()
  def valid?(%{"status" => status} = value, _) when map_size(value) == 1,
    do: status in ["incomplete", "ambiguous"]

  def valid?(
        %{
          "status" => "complete",
          "name" => name,
          "revision" => revision,
          "build_id" => build,
          "duration_us" => duration,
          "outcome" => outcome,
          "completed_at" => at
        } = value,
        handler_us
      )
      when map_size(value) == 7 and revision in 1..2_147_483_647 and
             handler_us in 0..86_400_000_000 and
             duration in 0..86_400_000_001 and duration <= handler_us + 1 and
             outcome in @outcomes do
    Instrumentation.operation_name?(name) and build?(build) and time?(at) and
      bytes(value) <= 512
  end

  def valid?(_, _), do: false

  defp time?("0000" <> _), do: false
  defp time?(at), do: Schema.timestamp?(at)

  # Validation restricts variable strings to unescaped ASCII. Count the fixed
  # JSON once, excluding the single digits used for the revision and duration here.
  @template %{
    "status" => "complete",
    "name" => "",
    "revision" => 0,
    "build_id" => "",
    "duration_us" => 0,
    "outcome" => "",
    "completed_at" => ""
  }
  @fixed_bytes byte_size(~s(,"operation":)) + byte_size(Jason.encode!(@template)) - 2

  @doc "Extra JSON bytes for a validated supplement in a nonempty evidence object."
  @spec bytes(map() | nil) :: non_neg_integer()
  def bytes(nil), do: 0

  def bytes(%{
        "status" => "complete",
        "name" => name,
        "revision" => revision,
        "build_id" => build,
        "duration_us" => duration,
        "outcome" => outcome,
        "completed_at" => at
      }) do
    @fixed_bytes + byte_size(name) + byte_size(build) + byte_size(outcome) + byte_size(at) +
      byte_size(Integer.to_string(revision)) + byte_size(Integer.to_string(duration))
  end

  def bytes(value), do: byte_size(~s(,"operation":)) + Event.encoded_bytes(value)
end

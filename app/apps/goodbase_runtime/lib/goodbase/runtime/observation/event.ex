defmodule GoodBase.Runtime.Observation.Event do
  @moduledoc """
  Validated ingress and history row. EMIT supplies a fresh, projected map with
  string keys. STORE supplies the commit sequence after checking the generation.
  Never serialize the wrapper. Only public/1 projects ordinary history.

  GROUP may supply a raw 32-byte epoch HMAC for a SELECT under explicit policy.
  No projector or no permission means :disabled. Missing keys never group.
  Only an authorized reducer may consume equality, and only SINK may project
  the payload of a trace row after checking header ownership and acknowledgement.
  """

  alias GoodBase.Runtime.Observation.Schema

  @derive {Inspect, only: [:epoch, :bytes]}
  @enforce_keys [:epoch, :visibility, :payload, :bytes]
  defstruct [:epoch, :visibility, :payload, :bytes, :equality]

  @typedoc """
  Required string keys are event_id, span_id, emitter_id, emitter_seq, kind,
  phase, at, mono_us, evidence and attrs. Optional keys are root_id,
  parent_span_id, view_id, run_id, duration_us and flags. Schema validates
  per-kind attributes. STORE adds seq and Cut.project/2 adds late on read.
  """
  @type payload :: %{
          required(binary()) => binary() | non_neg_integer() | boolean() | map() | [binary()]
        }
  @type equality :: :disabled | {:epoch_hmac, <<_::256>>}
  @type t :: %__MODULE__{
          epoch: binary(),
          visibility: :public | {:trace, binary()},
          payload: payload(),
          bytes: pos_integer(),
          equality: nil | <<_::256>>
        }
  @type result :: {:ok, t()} | {:error, :projection | :oversize}
  @max_seq 9_223_372_036_854_775_807
  @max_seq_bytes byte_size(Integer.to_string(@max_seq))
  @reserved_bytes byte_size(~s(,"seq":"")) + @max_seq_bytes

  @doc "Validates a public projection and reserves the widest commit sequence plus private bytes."
  @spec stage(binary(), payload(), Schema.labels(), equality()) :: result()
  def stage(epoch, payload, labels, equality \\ :disabled)
  def stage(_, %{"kind" => "beam.call"}, _, _), do: {:error, :projection}

  def stage(epoch, payload, labels, :disabled),
    do: build(epoch, payload, labels, :public, nil, 2048)

  def stage(
        epoch,
        %{"kind" => "db.query", "attrs" => %{"operation" => "SELECT"}} = payload,
        labels,
        {:epoch_hmac, <<key::binary-size(32)>>}
      ) do
    build(epoch, payload, labels, :public, :binary.copy(key), 2048)
  end

  def stage(_, _, _, _), do: {:error, :projection}

  @doc "Validates a private point against the reserved trace's process and frozen definition table."
  @spec trace(binary(), payload(), %{
          trace_id: binary(),
          process_id: binary(),
          definitions: %{binary() => binary()}
        }) :: result()
  def trace(
        epoch,
        %{
          "kind" => "beam.call",
          "attrs" => %{
            "trace_id" => trace,
            "process_id" => process,
            "definition_id" => definition,
            "mfa" => mfa
          }
        } = payload,
        %{trace_id: trace, process_id: process, definitions: definitions}
      )
      when is_map(definitions) and is_binary(trace) and byte_size(trace) == 35 and is_binary(mfa) and
             byte_size(mfa) <= 256 do
    if Map.fetch(definitions, definition) == {:ok, mfa} do
      build(
        epoch,
        payload,
        %{{"beam.call", "mfa"} => MapSet.new([mfa])},
        {:trace, :binary.copy(trace)},
        nil,
        1024
      )
    else
      {:error, :projection}
    end
  end

  def trace(_, _, _), do: {:error, :projection}

  @doc "Stamps an unstamped row and replaces the reservation with the exact retention charge."
  @spec commit(t(), binary(), pos_integer()) ::
          {:ok, t()} | {:error, :recorder_restarted | :invalid_sequence}
  def commit(%__MODULE__{epoch: previous}, epoch, _) when previous != epoch,
    do: {:error, :recorder_restarted}

  def commit(%__MODULE__{payload: data} = row, _, seq)
      when seq in 1..@max_seq and not is_map_key(data, "seq") do
    value = Integer.to_string(seq)
    bytes = row.bytes - @max_seq_bytes + byte_size(value)
    {:ok, %{row | payload: Map.put(data, "seq", value), bytes: bytes}}
  end

  def commit(_, _, _), do: {:error, :invalid_sequence}

  @doc "Returns only committed ordinary event fields, without private evidence or traversal annotations."
  @spec public(t()) :: {:ok, payload()} | :hidden
  def public(%__MODULE__{visibility: :public, payload: %{"seq" => _} = data}), do: {:ok, data}
  def public(_), do: :hidden

  defp build(epoch, payload, labels, visibility, key, limit) do
    if Schema.id?(epoch, "ep_") and Schema.valid?(payload, labels) do
      bytes = json_bytes(payload) + @reserved_bytes + if(key, do: 32, else: 0)

      if bytes <= limit do
        {:ok,
         %__MODULE__{
           epoch: :binary.copy(epoch),
           visibility: visibility,
           payload: copy(payload),
           equality: key,
           bytes: bytes
         }}
      else
        {:error, :oversize}
      end
    else
      {:error, :projection}
    end
  end

  @doc "Exact compact JSON size of a validated event or supplement, without building the JSON."
  @spec encoded_bytes(map()) :: pos_integer()
  def encoded_bytes(payload), do: json_bytes(payload)

  defp json_bytes(value) when is_binary(value) do
    if unescaped?(value),
      do: byte_size(value) + 2,
      else: IO.iodata_length(Jason.encode_to_iodata!(value))
  end

  defp json_bytes(value) when is_integer(value), do: byte_size(Integer.to_string(value))
  defp json_bytes(true), do: 4
  defp json_bytes(false), do: 5
  defp json_bytes([]), do: 2
  defp json_bytes(value) when is_map(value) and map_size(value) == 0, do: 2

  defp json_bytes(value) when is_list(value),
    do: Enum.reduce(value, 1, &(json_bytes(&1) + 1 + &2))

  defp json_bytes(value) when is_map(value) do
    :maps.fold(fn k, v, sum -> json_bytes(k) + json_bytes(v) + 2 + sum end, 1, value)
  end

  defp unescaped?(<<c, rest::binary>>) when c >= 0x20 and c not in [?", ?\\],
    do: unescaped?(rest)

  defp unescaped?(rest), do: rest == <<>>

  defp copy(value) when is_binary(value), do: :binary.copy(value)
  defp copy(value) when is_list(value), do: Enum.map(value, &copy/1)

  defp copy(value) when is_map(value),
    do: Map.new(value, fn {k, v} -> {:binary.copy(k), copy(v)} end)

  defp copy(value), do: value
end

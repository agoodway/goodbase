defmodule GoodBase.Search.Vectors.SpendAdapter do
  @moduledoc "One indexed embedding response per provider request, with independently verified usage."
  @behaviour GoodBase.Spending.Adapter
  alias GoodBase.Search.Vectors.{Authority, Manifest, Model, Paid}

  alias GoodBase.Spending.{Gate, Operation, Price}

  @doc "Largest input count and combined byte size the background operation can quote."
  def batch_limits(%{id: id, billing: {:spending, paths}}) do
    name = paths[:background]

    with {:ok, %{adapter: __MODULE__, maximum: %{"tokens" => max}} = op} <-
           Operation.normalize(name, Gate.operation(name)),
         %{
           model_id: ^id,
           max_inputs: count,
           max_bytes: bytes,
           tokens_per_byte: rate,
           overhead: extra
         } <- op.policy,
         true <- count in 1..512 and is_integer(bytes) and bytes > 0,
         true <- is_integer(rate) and rate > 0 and is_integer(extra) and extra >= 0 do
      size = min(bytes, div(max - extra, rate))
      %{count: count, bytes: affordable_bytes(op, 0, size)}
    else
      _ -> nil
    end
  end

  # The price ceiling may bind before the token ceiling, including per-line rounding.
  defp affordable_bytes(_, low, high) when low >= high, do: low

  defp affordable_bytes(op, low, high) do
    mid = div(low + high + 1, 2)
    tokens = mid * op.policy.tokens_per_byte + op.policy.overhead

    case Price.charge(op.lines, %{"tokens" => tokens}) do
      {:ok, %{"money" => money}} when money <= op.price_ceiling -> affordable_bytes(op, mid, high)
      _ -> affordable_bytes(op, low, mid - 1)
    end
  end

  @impl true
  def authorize(scope, id) do
    with %{id: ^id} = batch <- Manifest.live(id),
         true <- Paid.authorized?(batch, scope),
         :ok <- Authority.authorize(scope, batch),
         true <- Manifest.current?(batch) do
      :ok
    else
      _ -> {:error, :forbidden}
    end
  end

  @impl true
  def bound(%{model_id: id, inputs: inputs} = request, %{
        model_id: id,
        max_inputs: n,
        max_bytes: bytes,
        tokens_per_byte: rate,
        overhead: extra
      }) do
    with true <- is_integer(rate) and rate > 0 and is_integer(extra) and extra >= 0,
         true <- n in 1..512 and length(inputs) in 1..n,
         true <- Enum.all?(inputs, &(is_binary(&1) and String.valid?(&1))),
         size = Enum.sum_by(inputs, &byte_size/1),
         true <- is_integer(bytes) and size <= bytes,
         true <- Manifest.matches?(request) do
      {:ok, %{"tokens" => size * rate + extra}}
    else
      _ -> {:error, :unpriced}
    end
  end

  def bound(_, _), do: {:error, :unpriced}

  @impl true
  def send_once(%{model_id: id, inputs: texts} = request, limits, call_id) do
    with {:ok, m} <- Model.config(id),
         {:ok, units} <- bound(request, limits),
         true <- units["tokens"] <= limits.maximum["tokens"],
         {:confirmed, rows, usage, evidence} <-
           m.provider.embed_once(%{model: m.model, inputs: texts}, limits, call_id) do
      {:confirmed, decode(m, rows, length(texts)), usage, evidence}
    else
      {:unbilled, _} = free -> free
      _ -> {:unknown, nil}
    end
  end

  defp decode(m, rows, count) when is_list(rows) and length(rows) == count do
    vectors =
      for {{i, values}, expected} <- Enum.with_index(rows),
          i === expected,
          is_list(values),
          length(values) == m.dimensions,
          Enum.all?(values, &(is_number(&1) and abs(&1) <= 3.402_823_4e38)),
          m.distance != :cosine_distance or Enum.any?(values, &(&1 != 0)),
          do: Pgvector.new(values)

    if length(vectors) == count, do: {:ok, vectors}, else: :invalid
  rescue
    _ -> :invalid
  end

  defp decode(_, _, _), do: :invalid
end

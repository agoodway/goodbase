defmodule GoodBase.Runtime.Provider do
  @moduledoc """
  Trusted, read-only local summaries. Names and units are public, static schema.
  Callbacks must bound their own reads and avoid SQL, network, writes, logging
  payloads or starting work that outlives a request.
  """

  alias GoodBase.Runtime.Contract.Fields
  alias GoodBase.Runtime.Providers.Worker

  @type unit :: :count | :bytes | :milliseconds | :boolean
  @type descriptor :: %{key: String.t(), metrics: %{optional(atom()) => unit()}}
  @type snapshot :: %{
          status: :running | :stopped | :disabled | :unknown,
          pid: pid() | nil,
          metrics: %{optional(atom()) => non_neg_integer() | boolean()}
        }

  @doc "Static descriptors, independent of process or feature availability."
  @callback components() :: [descriptor()]

  @doc "Sample only the requested key within the supplied monotonic deadline."
  @callback snapshot(String.t(), %{deadline_ms: integer()}) ::
              {:ok, snapshot()} | {:error, :unavailable | :unsupported}

  @doc "Load a bounded, validated provider schema at generation startup."
  @spec descriptors(module(), non_neg_integer()) :: {:ok, [descriptor()]} | {:error, atom()}
  def descriptors(module, remaining) do
    Worker.run(System.monotonic_time(:millisecond) + 100, fn _deadline ->
      with true <- Code.ensure_loaded?(module),
           true <- function_exported?(module, :components, 0),
           true <- function_exported?(module, :snapshot, 2),
           rows <- module.components(),
           true <- Fields.list?(rows, remaining, &descriptor?/1) do
        {:ok, Enum.map(rows, fn row -> %{row | key: :binary.copy(row.key)} end)}
      else
        _ -> {:error, :invalid_provider}
      end
    end)
  end

  defp descriptor?(%{key: key, metrics: metrics} = row)
       when map_size(row) == 2 and is_map(metrics) and not is_struct(metrics) and
              map_size(metrics) <= 12 do
    Fields.name?(key) and
      Enum.all?(metrics, fn {name, unit} ->
        is_atom(name) and Fields.name?(Atom.to_string(name)) and
          unit in [:count, :bytes, :milliseconds, :boolean]
      end)
  end

  defp descriptor?(_), do: false

  @doc "Collect and project one summary before returning from the isolated worker."
  @spec read(module(), descriptor(), String.t(), map()) :: {:ok, map(), list()} | {:error, atom()}
  def read(module, descriptor, id, %{identify: identify, deadline_ms: deadline}) do
    Worker.run(deadline, fn limit ->
      case module.snapshot(descriptor.key, %{deadline_ms: limit}) do
        {:ok, result} -> project(result, descriptor.metrics, id, identify)
        {:error, code} when code in [:unavailable, :unsupported] -> {:error, code}
        _ -> {:error, :invalid_projection}
      end
    end)
  end

  defp project(%{status: status, pid: pid, metrics: metrics} = result, schema, id, identify)
       when map_size(result) == 3 and status in [:running, :stopped, :disabled, :unknown] do
    with true <- valid_metrics?(metrics, schema, status),
         {:ok, ref, gaps} <- reference(pid, status, identify) do
      data = %{
        "id" => id,
        "status" => Atom.to_string(status),
        "process_id" => ref,
        "metrics" => Map.new(metrics, fn {name, value} -> {Atom.to_string(name), value} end)
      }

      {:ok, data, gaps}
    else
      false -> {:error, :invalid_projection}
      {:error, _} = error -> error
    end
  end

  defp project(_, _, _, _), do: {:error, :invalid_projection}

  defp valid_metrics?(metrics, schema, status)
       when is_map(metrics) and not is_struct(metrics) and map_size(metrics) <= map_size(schema) do
    (status != :running or map_size(metrics) == map_size(schema)) and
      Enum.all?(metrics, fn {key, value} ->
        case Map.get(schema, key) do
          nil -> false
          :boolean -> is_boolean(value)
          _ -> Fields.count?(value)
        end
      end)
  end

  defp valid_metrics?(_, _, _), do: false

  defp reference(nil, _, _), do: {:ok, nil, []}

  defp reference(pid, status, identify)
       when is_pid(pid) and node(pid) == node() and status != :stopped do
    if Process.alive?(pid), do: issued(identify.(pid)), else: issued({:error, :process_gone})
  end

  defp reference(_, _, _), do: {:error, :invalid_projection}

  defp issued({:ok, ref}) do
    if Fields.id?(:process, ref), do: {:ok, ref, []}, else: {:error, :invalid_projection}
  end

  defp issued({:error, code}) when code in [:reference_limit, :process_gone] do
    {:ok, nil, [%{"section" => "component", "code" => Atom.to_string(code), "count" => 1}]}
  end

  defp issued({:error, code})
       when code in [:disabled, :stale_instance, :access_denied, :unavailable, :timeout],
       do: {:error, code}

  defp issued(_), do: {:error, :invalid_projection}
end

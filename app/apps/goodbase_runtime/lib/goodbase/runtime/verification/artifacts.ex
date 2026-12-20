defmodule GoodBase.Runtime.Verification.Artifacts do
  @moduledoc """
  Bounded local verification artifacts. Run identities and semantic validation
  belong to the evaluator. Only the in-process file API accepts paths.
  """

  alias GoodBase.Runtime.Verification.Artifacts.Assembly
  alias GoodBase.Runtime.Verification.Artifacts.Decoder
  alias GoodBase.Runtime.Verification.Artifacts.Manifest
  alias GoodBase.Runtime.Verification.Evaluator

  @small 16_384
  @run 262_144

  @doc "Decodes and checks a driver's manifest before acquisition."
  @spec decode_manifest(binary()) :: {:ok, map()} | {:error, :invalid_manifest}
  def decode_manifest(bytes) do
    with {:ok, manifest} <- Decoder.decode(bytes, @small, :invalid_manifest),
         true <- Manifest.valid?(manifest) do
      {:ok, manifest}
    else
      _ -> {:error, :invalid_manifest}
    end
  end

  @doc "Decodes policy syntax. The evaluator checks the policy for the requested mode."
  @spec decode_policy(binary()) :: {:ok, map()} | {:error, :invalid_policy}
  def decode_policy(bytes), do: Decoder.decode(bytes, @small, :invalid_policy)

  @doc "Checks run syntax, semantics and digest."
  @spec decode_run(binary(), module()) :: {:ok, map()} | {:error, atom()}
  def decode_run(bytes, evaluator \\ Evaluator) do
    with {:ok, run} <- Decoder.decode(bytes, @run, :invalid_run),
         :ok <- evaluator.validate_run(run) do
      {:ok, run}
    end
  end

  @doc "Freezes raw manifest and ordered projection JSON, with null slots for missing trials."
  @spec freeze(binary(), list(), String.t(), module()) :: {:ok, map()} | {:error, atom()}
  def freeze(manifest, trials, frozen_at, evaluator \\ Evaluator) do
    with {:ok, plan} <- decode_manifest(manifest),
         {:ok, projections} <- decode_trials(trials, length(plan["samples"])),
         {:ok, body} <- Assembly.assemble(plan, projections, frozen_at),
         run = Map.put(body, "run_id", evaluator.run_id(body)),
         {:ok, _} <- encode_run(run, evaluator) do
      {:ok, run}
    end
  end

  defp decode_trials(trials, count) when is_list(trials) and length(trials) == count do
    Enum.reduce_while(Enum.reverse(trials), {:ok, []}, fn
      nil, {:ok, acc} ->
        {:cont, {:ok, [nil | acc]}}

      bytes, {:ok, acc} ->
        case Decoder.decode(bytes, 65_536, :invalid_trial) do
          {:ok, trial} -> {:cont, {:ok, [trial | acc]}}
          error -> {:halt, error}
        end
    end)
  end

  defp decode_trials(_, _), do: {:error, :invalid_trial}

  defp encode_run(run, evaluator) do
    case Jason.encode(run) do
      {:ok, bytes} when byte_size(bytes) > @run -> {:error, :output_limit}
      {:ok, bytes} -> with :ok <- evaluator.validate_run(run), do: {:ok, bytes}
      {:error, _} -> {:error, :invalid_run}
    end
  end

  @doc "Reads at most one byte beyond the file limit, even if the file grows."
  @spec read_run(Path.t(), module()) :: {:ok, map()} | {:error, atom()}
  # sobelow_skip ["Traversal.FileModule"]
  def read_run(path, evaluator \\ Evaluator) do
    case File.open(path, [:read, :binary, :raw], &:file.read(&1, @run + 1)) do
      {:ok, {:ok, bytes}} -> decode_run(bytes, evaluator)
      {:ok, :eof} -> {:error, :invalid_run}
      _ -> {:error, :read_failed}
    end
  end

  @doc "Publishes a complete 0600 file with an exclusive hard link in the same directory."
  @spec write_run(map(), Path.t(), module()) :: :ok | {:error, atom()}
  def write_run(run, path, evaluator \\ Evaluator) do
    with {:ok, bytes} <- encode_run(run, evaluator) do
      name = ".gb-run-" <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
      temporary = Path.join(Path.dirname(path), name)
      publish(temporary, path, bytes)
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp publish(temporary, path, bytes) do
    case File.open(temporary, [:write, :binary, :exclusive, :raw]) do
      {:ok, file} ->
        try do
          result = with :ok <- File.chmod(temporary, 0o600), do: :file.write(file, bytes)
          closed = File.close(file)

          if result == :ok and closed == :ok and File.ln(temporary, path) == :ok,
            do: :ok,
            else: {:error, :write_failed}
        after
          File.rm(temporary)
        end

      _ ->
        {:error, :write_failed}
    end
  end
end

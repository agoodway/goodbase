defmodule GoodBaseBench.Result do
  @moduledoc """
  Reads and writes benchmark runs, including runs with failed checks.
  Comparison requires passing checks and matching evidence on both sides.
  The caller checks profile-specific completeness before comparing.
  """

  @profiles for name <- ~w(core collector all runtime runtime_sparse),
                suffix <- ["", ".smoke"],
                do: name <> suffix
  @check ~w(id scope)
  @point ~w(scenario input metric statistic)

  def read(path) do
    with {:ok, contents} <- File.read(path),
         {:ok, run} <- JSON.decode(contents),
         {:ok, _} <- validate(run) do
      {:ok, run}
    else
      {:error, reason} when is_atom(reason) -> file_error(path, reason)
      {:error, reason} when is_tuple(reason) -> {:error, "invalid JSON in #{path}"}
      error -> error
    end
  end

  def write(path, run) do
    with {:ok, _} <- validate(run) do
      case File.write(path, JSON.encode_to_iodata!(run), [:exclusive]) do
        :ok -> :ok
        {:error, reason} -> file_error(path, reason)
      end
    end
  end

  defp file_error(path, reason), do: {:error, "#{path}: #{:file.format_error(reason)}"}

  @doc """
  Returns candidate minus baseline in baseline order. Percent is the raw
  change, not a performance verdict, and is null for a nonpositive baseline.
  """
  def compare(base, candidate) do
    with {:ok, a} <- validate(base),
         {:ok, b} <- validate(candidate),
         :ok <- passing(a.checks),
         :ok <- passing(b.checks),
         :ok <- compatible(base, candidate, ~w(profile environment)),
         :ok <- same_keys(a.checks, b.checks, "check"),
         :ok <- same_keys(a.points, b.points, "measurement") do
      deltas(base["measurements"], b.points)
    end
  rescue
    ArithmeticError -> {:error, "measurement delta out of range"}
  end

  defp validate(%{"profile" => "runtime.smoke", "budget" => report} = run) when is_map(report) do
    validate(Map.delete(run, "budget"))
  end

  defp validate(%{"environment" => env, "checks" => checks, "measurements" => points} = run)
       when map_size(run) == 5 do
    if run["profile"] in @profiles and text?(run["revision"]) and environment?(env) do
      with {:ok, checks} <- index(checks, @check, "check", &check?/1),
           {:ok, points} <- index(points, @point, "measurement", &point?/1) do
        {:ok, %{checks: checks, points: points}}
      end
    else
      {:error, "invalid profile, revision or environment"}
    end
  end

  defp validate(_), do: {:error, "invalid benchmark run"}

  defp environment?(
         %{"schedulers" => n, "dependencies" => %{"benchee" => _, "statistex" => _} = deps} = env
       ) do
    map_size(env) == 6 and is_integer(n) and n > 0 and Enum.all?(Map.values(deps), &text?/1) and
      Enum.all?(~w(otp elixir arch cpu_model), &text?(env[&1]))
  end

  defp environment?(_), do: false

  defp text?(s), do: is_binary(s) and String.valid?(s) and String.trim(s) != ""

  defp index([_ | _] = rows, fields, label, valid?) do
    Enum.reduce_while(rows, {:ok, %{}}, fn row, {:ok, acc} ->
      if is_map(row) and Enum.all?(fields, &text?(row[&1])) and valid?.(row) do
        key = Map.take(row, fields)

        if Map.has_key?(acc, key) do
          {:halt, {:error, "duplicate #{label}: #{inspect(key)}"}}
        else
          {:cont, {:ok, Map.put(acc, key, row)}}
        end
      else
        {:halt, {:error, "invalid #{label}: #{inspect(row)}"}}
      end
    end)
  end

  defp index(_, _, label, _), do: {:error, "expected a nonempty list of #{label}s"}

  defp check?(row), do: map_size(row) == 3 and row["status"] in ["pass", "fail"]

  defp point?(row) do
    is_number(row["value"]) and text?(row["unit"]) and samples?(row)
  end

  defp samples?(%{"n" => n, "sample_unit" => unit} = row),
    do: map_size(row) == 8 and is_integer(n) and n > 0 and text?(unit)

  defp samples?(row),
    do:
      map_size(row) == 6 and
        row["metric"] not in ~w(latency throughput reductions allocation idle_before_start)

  defp passing(checks) do
    case Enum.find(checks, fn {_, row} -> row["status"] == "fail" end) do
      nil -> :ok
      {key, _} -> {:error, "failed check: #{inspect(key)}"}
    end
  end

  defp same_keys(a, b, label) do
    case Enum.find(Map.keys(a), &(not Map.has_key?(b, &1))) ||
           Enum.find(Map.keys(b), &(not Map.has_key?(a, &1))) do
      nil -> :ok
      key -> {:error, "unmatched #{label}: #{inspect(key)}"}
    end
  end

  defp compatible(a, b, fields) do
    case Enum.find(fields, &(a[&1] != b[&1])) do
      nil -> :ok
      field -> {:error, "incompatible #{field}: #{inspect(a[field])} vs #{inspect(b[field])}"}
    end
  end

  defp deltas(points, candidates) do
    Enum.reduce_while(points, {:ok, []}, fn point, {:ok, rows} ->
      other = Map.fetch!(candidates, Map.take(point, @point))

      case compatible(point, other, ~w(unit sample_unit)) do
        :ok -> {:cont, {:ok, [delta(point, other) | rows]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      error -> error
    end
  end

  defp delta(point, other) do
    base = point["value"]
    change = other["value"] - base

    Map.merge(Map.take(point, @point ++ ~w(unit sample_unit)), %{
      "baseline" => base,
      "candidate" => other["value"],
      "absolute_delta" => change,
      "percent" => if(base > 0, do: 100 * change / base)
    })
  end
end

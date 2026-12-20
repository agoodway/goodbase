defmodule GoodBase.Runtime.Verification.Artifacts.Helper do
  @moduledoc """
  One local request per process, terminated by EOF (2 MiB maximum).
  The closed request objects are:

      {"mode":"assert","run":"...","policy":"..."}
      {"mode":"compare","baseline":"...","candidate":"...","policy":"..."}
      {"mode":"freeze","manifest":"...","trials":["...",null]}

  Each string is the original JSON text. Trials are ordered save.facts objects
  extended with environment and build_id, optionally examined (source event
  count). Only an explicitly missing sample uses null. The caller enforces
  acquisition deadlines and scan allowances before requesting each trial.

  One JSON line is returned. Success is {"ok":true,"data":...} with the
  report or the run object for publication. A run is not a claim of
  publication. The 64 KiB display limit applies to reports. The private freeze
  channel carries up to 256 KiB of run data plus the wrapper. On failure,
  ok is false and status, exit_code, timestamp, schema and error are present.
  The CLI owns the public envelope, publication and process exit.
  """

  alias GoodBase.Runtime.Verification.Artifacts
  alias GoodBase.Runtime.Verification.Artifacts.Decoder
  alias GoodBase.Runtime.Verification.Evaluator

  @input 2_097_152
  @invalid [:invalid_request, :invalid_manifest, :invalid_policy, :invalid_run, :invalid_trial]

  @doc "Reads a bounded request from standard input and writes one reply."
  @spec run([String.t()]) :: :ok
  def run(args) do
    encoding = :io.getopts(:standard_io)[:encoding]
    :ok = :io.setopts(:standard_io, encoding: :latin1)

    try do
      bytes = if args == [], do: IO.binread(:stdio, @input + 1)
      IO.binwrite(reply(bytes))
    after
      :io.setopts(:standard_io, encoding: encoding)
    end
  end

  @doc "Handles one request with a trusted local evaluator and UTC clock."
  @spec reply(term(), module(), String.t()) :: binary()
  def reply(
        bytes,
        evaluator \\ Evaluator,
        now \\ DateTime.to_iso8601(DateTime.utc_now(:microsecond))
      ) do
    with {:ok, request} <- Decoder.decode(bytes, @input, :invalid_request),
         {:ok, data} <- dispatch(request, evaluator, now) do
      success(data, now)
    else
      {:error, code} -> failure(code, now)
    end
  rescue
    UndefinedFunctionError -> failure(:evaluator_unavailable, now)
    _ -> failure(:internal_error, now)
  end

  defp dispatch(%{"mode" => "assert", "run" => run, "policy" => policy} = request, evaluator, now)
       when map_size(request) == 3 do
    with {:ok, candidate} <- Artifacts.decode_run(run, evaluator),
         {:ok, checks} <- Artifacts.decode_policy(policy) do
      evaluator.evaluate(:assert, nil, candidate, checks, now)
    end
  end

  defp dispatch(
         %{"mode" => "compare", "baseline" => base, "candidate" => run, "policy" => policy} =
           request,
         evaluator,
         now
       )
       when map_size(request) == 4 do
    with {:ok, baseline} <- Artifacts.decode_run(base, evaluator),
         {:ok, candidate} <- Artifacts.decode_run(run, evaluator),
         {:ok, checks} <- Artifacts.decode_policy(policy) do
      evaluator.evaluate(:compare, baseline, candidate, checks, now)
    end
  end

  defp dispatch(
         %{"mode" => "freeze", "manifest" => manifest, "trials" => trials} = request,
         evaluator,
         now
       )
       when map_size(request) == 3, do: Artifacts.freeze(manifest, trials, now, evaluator)

  defp dispatch(_, _, _), do: {:error, :invalid_request}

  defp success(%{"schema" => "gb.runtime.run.v1"} = run, _), do: line(%{ok: true, data: run})

  defp success(%{"schema" => "gb.runtime.report.v1"} = report, now) do
    bytes = line(%{ok: true, data: report})
    if byte_size(bytes) <= 65_536, do: bytes, else: trim_refs(report, now)
  end

  defp trim_refs(report, now) do
    checks =
      Enum.map(report["checks"], fn row ->
        %{row | "refs" => [], "omitted_refs" => row["omitted_refs"] + length(row["refs"])}
      end)

    bytes = line(%{ok: true, data: %{report | "checks" => checks}})
    if byte_size(bytes) <= 65_536, do: bytes, else: failure(:output_limit, now)
  end

  defp failure(code, now) do
    {status, exit} = if code in @invalid, do: {"invalid", 2}, else: {"error", 4}

    line(%{
      ok: false,
      schema: "gb.runtime.error.v1",
      timestamp: now,
      status: status,
      exit_code: exit,
      error: %{code: code, retryable: false, field: nil}
    })
  end

  defp line(object), do: Jason.encode!(object) <> "\n"
end

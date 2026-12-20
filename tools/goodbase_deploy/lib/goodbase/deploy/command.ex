defmodule GoodBase.Deploy.Command do
  @moduledoc "Bounded argv execution and validation of remote release results."
  alias GoodBase.Deploy.Config

  def args(r),
    do:
      Enum.flat_map(Config.identity(), fn k ->
        ["--" <> String.replace(to_string(k), "_", "-"), to_string(Map.fetch!(r, k))]
      end)

  def env(r),
    do:
      Map.new(Config.identity(), fn k ->
        {"GOODBASE_DEPLOY_" <> String.upcase(to_string(k)), to_string(Map.fetch!(r, k))}
      end)

  def result(expected, code, stdout) do
    fields =
      Map.new(Config.identity(), fn k ->
        {to_string(k), Map.get(expected, k, expected[to_string(k)])}
      end)

    with "sha256:" <> sha <- fields["digest"],
         true <- Config.hash?(sha) and Config.hash?(fields["plugin_fingerprint"]),
         true <- Config.name?(fields["environment"]) and Config.name?(fields["deployment_id"]),
         true <- is_integer(fields["generation"]) and fields["generation"] > 0,
         %{
           "phase" => "post_deploy",
           "status" => status,
           "completed" => c,
           "pending" => p,
           "failures" => failures
         } = report <-
           stdout |> String.trim_trailing() |> String.split("\n") |> List.last() |> JSON.decode!(),
         true <- Enum.all?(fields, fn {k, v} -> v != nil and report[k] === v end),
         true <- is_integer(c) and c >= 0 and is_integer(p) and p >= 0 and is_list(failures) do
      case {code, status, p, failures} do
        {0, "ok", 0, []} -> :ok
        {75, "busy", _, _} -> {:error, :busy}
        {1, "blocked", _, _} -> {:error, :blocked}
        {1, "stale", _, _} -> {:error, :stale}
        _ -> {:error, :unknown}
      end
    else
      _ -> {:error, :unknown}
    end
  rescue
    _ -> {:error, :unknown}
  end

  def exec(program, args, ms, opts \\ []) when is_integer(ms) and ms > 0 and ms <= 3_600_000 do
    redirect = if opts[:merge], do: ~S(exec "$@" 2>&1), else: ~S(exec "$@" 2>/dev/null)
    argv = ["-k", "1", Float.to_string(ms / 1000), "sh", "-c", redirect, "deploy", program | args]

    port =
      Port.open({:spawn_executable, System.find_executable("timeout")}, [
        :binary,
        :exit_status,
        args: argv
      ])

    try do
      collect(port, "", System.monotonic_time(:millisecond) + ms + 1500)
    after
      if Port.info(port), do: Port.close(port)
    end
  rescue
    _ -> {:error, :unknown}
  end

  defp collect(port, data, deadline) do
    receive do
      {^port, {:data, chunk}} when byte_size(data) + byte_size(chunk) <= 4_194_304 ->
        collect(port, data <> chunk, deadline)

      {^port, {:exit_status, n}} when n not in [124, 137] ->
        {:ok, n, data}

      {^port, _} ->
        {:error, :unknown}
    after
      max(0, deadline - System.monotonic_time(:millisecond)) -> {:error, :unknown}
    end
  end
end

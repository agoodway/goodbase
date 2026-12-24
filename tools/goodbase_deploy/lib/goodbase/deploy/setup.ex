defmodule GoodBase.Deploy.Setup do
  @moduledoc """
  Classifies `bin/setup-check --json` after postdeploy succeeded.

  The result is the setup evidence stored on the deployment record:
  `"status"` is `"ok"`, `"pending"`, `"failed"` or `"unavailable"`, and
  `"summary"` is the one line the CLI prints. Only `"failed"`, a strict
  check (`GOODBASE_SETUP_STRICT=1` on the target) that exits 1 with pending
  required steps, changes the deployment's result. A check that cannot run or
  answers in an unknown shape is `"unavailable"` and only warns.
  """

  @shown 5

  def result({:ok, code, stdout}) when is_integer(code) and is_binary(stdout) do
    case {code, report(stdout)} do
      {_, nil} ->
        unavailable("exit #{code} without a setup report", code)

      {1, %{"error" => error}} when is_binary(error) ->
        unavailable("configuration error: " <> String.slice(error, 0, 200), code)

      {0, %{"error" => nil, "pending" => []} = r} ->
        build("ok", code, r)

      {0, %{"error" => nil} = r} ->
        build("pending", code, r)

      {1, %{"error" => nil, "strict" => true, "pending" => [_ | _]} = r} ->
        build("failed", code, r)

      _ ->
        unavailable("exit #{code} with an unexpected setup report", code)
    end
  end

  def result(:unsupported), do: unavailable("this provider adapter has no setup check", nil)
  def result({:error, :unsupported}), do: unavailable("the target does not support it", nil)
  def result(_), do: unavailable("setup check did not run", nil)

  defp report(stdout) do
    with line when is_binary(line) <- stdout |> String.trim() |> String.split("\n") |> List.last(),
         {:ok, %{"version" => v, "mode" => "check", "providers" => p, "pending" => pending} = r}
         when is_integer(v) and v >= 1 and is_list(p) and is_list(pending) <- JSON.decode(line),
         true <-
           Enum.all?(
             pending,
             &match?(%{"provider" => a, "step" => b} when is_binary(a) and is_binary(b), &1)
           ) do
      r
    else
      _ -> nil
    end
  end

  defp build(status, code, r) do
    steps = Enum.map(r["pending"], &(&1["provider"] <> "/" <> &1["step"]))

    %{
      "status" => status,
      "exit_code" => code,
      "strict" => r["strict"] == true,
      "pending" => steps,
      "report" => r,
      "summary" => summary(status, steps, length(r["providers"]))
    }
  end

  defp unavailable(reason, code) do
    %{
      "status" => "unavailable",
      "exit_code" => code,
      "strict" => nil,
      "pending" => [],
      "report" => nil,
      "summary" => "Setup check unavailable (#{reason}); deployment result unchanged."
    }
  end

  defp summary("ok", _, 0), do: "Setup: no setup providers configured."
  defp summary("ok", _, 1), do: "Setup: all required steps done (1 provider)."
  defp summary("ok", _, n), do: "Setup: all required steps done (#{n} providers)."

  defp summary("pending", steps, _),
    do: "Setup: #{count(steps)} pending: #{list(steps)}. See /admin/setup."

  defp summary("failed", steps, _),
    do: "Setup failed in strict mode: #{count(steps)} pending: #{list(steps)}."

  defp count([_]), do: "1 required step"
  defp count(steps), do: "#{length(steps)} required steps"

  defp list(steps) when length(steps) > @shown,
    do: Enum.join(Enum.take(steps, @shown), ", ") <> " and #{length(steps) - @shown} more"

  defp list(steps), do: Enum.join(steps, ", ")
end

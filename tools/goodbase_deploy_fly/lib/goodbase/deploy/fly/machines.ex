defmodule GoodBase.Deploy.Fly.Machines do
  @moduledoc "Require complete process and region coverage before choosing a running web Machine."
  alias GoodBase.Deploy.Fly.CLI

  def await(t, r) do
    case Map.get(t, :poll_ms, 180_000) do
      ms when is_integer(ms) and ms in 0..900_000 ->
        poll(t, r, System.monotonic_time(:millisecond) + ms)

      _ ->
        {:error, :failed}
    end
  end

  defp poll(t, r, deadline) do
    case observe(t, r) do
      {:ok, _, _} ->
        :ok

      {:error, :unverified} = error ->
        if System.monotonic_time(:millisecond) + 1000 < deadline do
          Process.sleep(1000)
          poll(t, r, deadline)
        else
          error
        end

      error ->
        error
    end
  end

  def observe(t, r) do
    with {:ok, list} <- CLI.list(t) do
      machines = Enum.map(list, &machine(&1, t, r))
      expected = for {name, {_, regions}} <- t.groups, region <- regions, do: {name, region}
      actual = Enum.map(machines, &{&1.process, &1.region})
      web = Enum.find(machines, &(&1.group == :web and &1.state == :running))

      if web && MapSet.new(expected) == MapSet.new(actual) &&
           length(Enum.uniq_by(machines, & &1.id)) == length(machines) do
        {:ok, web.id, machines}
      else
        {:error, :unverified}
      end
    end
  catch
    :unverified -> {:error, :unverified}
  end

  defp machine(
         %{
           "id" => id,
           "region" => region,
           "state" => state,
           "image_ref" => %{
             "digest" => digest,
             "registry" => "registry.fly.io",
             "repository" => app
           },
           "config" => %{
             "image" => image,
             "metadata" => %{"fly_process_group" => process},
             "env" => env
           }
         } = m,
         t,
         r
       )
       when is_binary(id) and is_map(env) and app == t.app and digest == r.digest and
              image == r.image do
    with true <- Regex.match?(~r/\A[a-z0-9]+\z/, id),
         {group, regions} <- t.groups[process],
         true <- region in regions,
         true <- Enum.all?(CLI.env(r), fn {k, v} -> env[k] == v end),
         {status, checks} <- health(state, m["checks"], m["config"]) do
      %{
        id: id,
        process: process,
        region: region,
        group: group,
        state: status,
        checks: checks,
        digest: digest,
        revision: env["GOODBASE_DEPLOY_REVISION"]
      }
    else
      _ -> throw(:unverified)
    end
  end

  defp machine(_, _, _), do: throw(:unverified)

  defp health("stopped", _, _), do: {:stopped, :configured}

  defp health("started", [_ | _] = checks, config) do
    named = Map.keys(config["checks"] || %{})

    service_count =
      Enum.sum(for service <- config["services"] || [], do: length(service["checks"] || []))

    passing =
      for %{"name" => name, "status" => "passing"} <- checks,
          is_binary(name) and name != "",
          do: name

    if length(Enum.uniq(passing)) == length(checks) and
         Enum.all?(named, &(&1 in passing)) and
         length(passing -- named) >= service_count,
       do: {:running, :passed}
  rescue
    _ -> nil
  end

  defp health(_, _, _), do: nil
end

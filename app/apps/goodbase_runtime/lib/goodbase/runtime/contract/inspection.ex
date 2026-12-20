defmodule GoodBase.Runtime.Contract.Inspection do
  @moduledoc """
  Closed public P1 shapes. Only names from trusted app and provider catalogs
  may be supplied by collectors. Provider enforces metric declarations before
  this final wire check. List counts describe the main collection in data.
  """
  alias GoodBase.Runtime.Contract.{Features, Fields}
  alias GoodBase.Runtime.Contract.Features

  @checks ~w(core.supervisor web.supervisor core.repo web.endpoint core.settings_cache)

  @doc "Validate projected data without converting arbitrary terms to strings."
  @spec valid?(term(), term()) :: boolean()
  def valid?("hello", data), do: Fields.object?(data, hello())

  def valid?("discover", data) do
    Fields.object?(data, %{
      "instances" => &Fields.list?(&1, 32, fn row -> instance?(row) end),
      "stale_count" => &(&1 in 0..32)
    })
  end

  def valid?("overview", data) do
    Features.advertised?(data) and
      collection?(data, "apps", 64, &app?/1, %{
        "started_at" => &Fields.timestamp?/1,
        "environment" => &(&1 == "dev"),
        "build_id" => &(is_nil(&1) or Fields.id?(:build, &1)),
        "uptime_ms" => &Fields.count?/1,
        "elixir_version" => &version?/1,
        "otp_release" => &version?/1,
        "schedulers_online" => &Fields.count?/1,
        "process_count" => &Fields.count?/1,
        "process_limit" => &Fields.count?/1,
        "run_queue" => &Fields.count?/1,
        "operations" => &is_list/1,
        "roots" => &Fields.list?(&1, 2, fn root -> root in ["core", "web"] end),
        "component_count" => &(&1 in 0..64),
        "capabilities" => &is_list/1
      })
  end

  def valid?("health", data) do
    collection?(data, "checks", 5, &check?/1, %{"status" => &(&1 in ~w(ok unknown degraded))})
  end

  def valid?("supervision", data), do: collection?(data, "nodes", 100, &node?/1)

  def valid?("processes", data) do
    collection?(data, "processes", 100, &row?/1, %{
      "population_at_start" => &(&1 in 0..10_000),
      "examined" => &(&1 in 0..512)
    })
  end

  def valid?("process", data), do: Fields.object?(data, %{"process" => &row?/1})

  def valid?("components", data), do: collection?(data, "components", 64, &descriptor?/1)

  def valid?("component", data) do
    Fields.object?(data, %{
      "id" => &Fields.id?(:component, &1),
      "status" => &(&1 in ~w(running stopped disabled unknown)),
      "process_id" => &process_id?/1,
      "metrics" => &metrics?(&1, fn v -> is_boolean(v) or Fields.count?(v) end)
    }) and valid_component?(data)
  end

  def valid?(_, _), do: false

  defp instance?(row) do
    Fields.object?(row, Map.put(hello(), "runtime_id", &Fields.id?(:runtime, &1)))
  end

  defp hello, do: %{"started_at" => &Fields.timestamp?/1, "protocol_versions" => &(&1 === [1])}
  defp process_id?(id), do: is_nil(id) or Fields.id?(:process, id)
  defp component_id?(id), do: is_nil(id) or Fields.id?(:component, id)

  defp version?(v),
    do: is_binary(v) and byte_size(v) <= 96 and Regex.match?(~r/\A[0-9][0-9a-zA-Z.+_-]*\z/, v)

  defp collection?(data, key, cap, check, extra \\ %{}) do
    schema =
      Map.merge(extra, %{
        key => &Fields.list?(&1, cap, check),
        "returned" => &Fields.count?/1,
        "total" => &(is_nil(&1) or Fields.count?(&1))
      })

    Fields.object?(data, schema) and data["returned"] == length(data[key]) and
      (is_nil(data["total"]) or data["total"] >= data["returned"])
  end

  defp app?(app) do
    Fields.object?(app, %{"id" => &app_id?/1, "started" => &is_boolean/1})
  end

  defp app_id?(id),
    do: is_binary(id) and byte_size(id) <= 96 and Regex.match?(~r/\A[a-z][a-z0-9_]*\z/, id)

  defp check?(row) do
    Fields.object?(row, %{
      "id" => &(&1 in @checks),
      "status" => &(&1 in ~w(pass fail unknown)),
      "process_id" => &process_id?/1
    })
  end

  defp node?(node) do
    Fields.object?(node, %{
      "index" => &Fields.count?/1,
      "parent_index" => &(is_nil(&1) or Fields.count?(&1)),
      "root" => &(&1 in ~w(core web)),
      "kind" => &(&1 in ~w(supervisor worker)),
      "state" => &(&1 in ~w(running restarting undefined gone unknown)),
      "component_id" => &component_id?/1,
      "process_id" => &process_id?/1
    })
  end

  defp row?(row) do
    Fields.object?(row, %{
      "process_id" => &process_id?/1,
      "component_id" => &component_id?/1,
      "status" =>
        &(&1 in ~w(running runnable waiting suspended garbage_collecting exiting unknown)),
      "message_queue_len" => &Fields.count?/1,
      "memory_bytes" => &Fields.count?/1,
      "reductions" => &Fields.count?/1
    })
  end

  defp descriptor?(row) do
    Fields.object?(row, %{
      "id" => &Fields.id?(:component, &1),
      "metrics" => &metrics?(&1, fn unit -> unit in ~w(count bytes milliseconds boolean) end)
    })
  end

  defp metrics?(metrics, check)
       when is_map(metrics) and not is_struct(metrics) and map_size(metrics) <= 12 do
    Enum.all?(metrics, fn {key, value} -> Fields.name?(key) and check.(value) end)
  end

  defp metrics?(_, _), do: false

  defp valid_component?(%{"status" => "stopped", "process_id" => pid}) when not is_nil(pid),
    do: false

  defp valid_component?(%{
         "id" => "core.settings_cache",
         "metrics" => metrics,
         "status" => status
       }) do
    allowed = ~w(entry_count memory_bytes)

    (status != "running" or map_size(metrics) == 2) and
      Enum.all?(metrics, fn {k, v} -> k in allowed and Fields.count?(v) end)
  end

  defp valid_component?(%{"id" => id, "metrics" => metrics})
       when id in @checks or id == "core.debug_log", do: metrics == %{}

  defp valid_component?(_), do: true
end

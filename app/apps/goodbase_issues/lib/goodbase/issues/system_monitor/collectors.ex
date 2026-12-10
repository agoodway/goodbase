defmodule GoodBase.Issues.SystemMonitor.Collectors do
  @moduledoc """
  Collects BEAM-native and `:os_mon` system resource metrics for
  `GoodBase.Issues.SystemMonitor`.
  """

  @pseudo_fs_prefixes ~w(/dev /proc /sys /run /snap /boot/efi)

  @doc """
  Collects the current value for `metric_key`. Returns `{:ok, value}` (or
  `{:ok, [{mount, percent}]}` for `:disk_percent`) or `:error` on failure.
  """
  @spec collect(atom()) :: {:ok, number()} | {:ok, [{String.t(), float()}]} | :error
  def collect(:memory_total_mb), do: {:ok, :erlang.memory(:total) / (1024 * 1024)}
  def collect(:memory_processes_mb), do: {:ok, :erlang.memory(:processes) / (1024 * 1024)}
  def collect(:process_count), do: {:ok, :erlang.system_info(:process_count)}
  def collect(:atom_count), do: {:ok, :erlang.system_info(:atom_count)}
  def collect(:port_count), do: {:ok, :erlang.system_info(:port_count)}
  def collect(:run_queue_length), do: {:ok, :erlang.statistics(:run_queue)}

  def collect(:cpu_percent) do
    case :cpu_sup.util() do
      {:error, _reason} -> :error
      util when is_number(util) -> {:ok, util}
    end
  catch
    _kind, _reason -> :error
  end

  def collect(:disk_percent) do
    case :disksup.get_disk_data() do
      disks when is_list(disks) ->
        results =
          disks
          |> Enum.reject(fn {id, _total_kb, _percent} -> pseudo_filesystem?(to_string(id)) end)
          |> Enum.map(fn {id, _total_kb, percent} -> {to_string(id), percent * 1.0} end)

        {:ok, results}
    end
  catch
    _kind, _reason -> :error
  end

  def collect(:system_memory_percent) do
    case collect_memsup() do
      {:ok, %{system_memory_percent: pct}} -> {:ok, pct}
      :error -> :error
    end
  end

  def collect(:swap_percent) do
    case collect_memsup() do
      {:ok, %{swap_percent: pct}} -> {:ok, pct}
      :error -> :error
    end
  end

  @doc """
  Collects both `:system_memory_percent` and `:swap_percent` in a single
  `:memsup.get_system_memory_data/0` call.
  """
  @spec collect_memsup() ::
          {:ok, %{system_memory_percent: float(), swap_percent: float()}} | :error
  def collect_memsup do
    data = :memsup.get_system_memory_data()
    total = Keyword.get(data, :total_memory, 0)
    free = Keyword.get(data, :free_memory, 0)
    total_swap = Keyword.get(data, :total_swap, 0)
    free_swap = Keyword.get(data, :free_swap, 0)

    if total > 0 do
      mem_pct = (total - free) / total * 100
      swap_pct = if total_swap > 0, do: (total_swap - free_swap) / total_swap * 100, else: 0.0
      {:ok, %{system_memory_percent: mem_pct, swap_percent: swap_pct}}
    else
      :error
    end
  catch
    _kind, _reason -> :error
  end

  @doc "Returns `true` when the collector for `metric_key` is available on this host."
  @spec available?(atom()) :: boolean()
  def available?(:cpu_percent), do: process_alive?(:cpu_sup)
  def available?(:disk_percent), do: process_alive?(:disksup)
  def available?(:system_memory_percent), do: process_alive?(:memsup)
  def available?(:swap_percent), do: process_alive?(:memsup)
  def available?(_other), do: true

  defp process_alive?(name) do
    case Process.whereis(name) do
      nil -> false
      pid -> Process.alive?(pid)
    end
  end

  defp pseudo_filesystem?(mount) do
    Enum.any?(@pseudo_fs_prefixes, &String.starts_with?(mount, &1))
  end
end

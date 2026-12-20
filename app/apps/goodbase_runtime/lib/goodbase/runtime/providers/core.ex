defmodule GoodBase.Runtime.Providers.Core do
  @moduledoc "Local process presence and aggregate settings cache size."
  @behaviour GoodBase.Runtime.Provider

  alias GoodBase.Settings.Cache

  @impl true
  def components do
    [
      %{key: "supervisor", metrics: %{}},
      %{key: "repo", metrics: %{}},
      %{key: "debug_log", metrics: %{}},
      %{key: "settings_cache", metrics: %{entry_count: :count, memory_bytes: :bytes}}
    ]
  end

  @impl true
  def snapshot("supervisor", _), do: presence(GoodBase.Supervisor)
  def snapshot("repo", _), do: presence(GoodBase.Repo)
  def snapshot("debug_log", _), do: presence(GoodBase.DebugLog.Supervisor)

  def snapshot("settings_cache", _) do
    with pid when is_pid(pid) <- Process.whereis(Cache),
         %{running?: true, entry_count: count, memory_bytes: bytes} <- Cache.info() do
      {:ok, %{status: :running, pid: pid, metrics: %{entry_count: count, memory_bytes: bytes}}}
    else
      _ -> stopped()
    end
  end

  @doc "Project a fixed local registration without querying the target."
  @spec presence(atom()) :: {:ok, GoodBase.Runtime.Provider.snapshot()}
  def presence(name) do
    case Process.whereis(name) do
      nil -> stopped()
      pid -> {:ok, %{status: :running, pid: pid, metrics: %{}}}
    end
  end

  defp stopped, do: {:ok, %{status: :stopped, pid: nil, metrics: %{}}}
end

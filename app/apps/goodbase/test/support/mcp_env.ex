defmodule GoodBase.MCPEnv do
  @moduledoc """
  Test helpers that change the global `GoodBase.MCP` application env and the
  running MCP server, and restore both when the test (or, from `setup_all`,
  the module) exits.

  The test env serves `GoodBase.MCP.DefaultServer`, as a fresh clone does.
  Upstream tests that need the fixture tools install
  `GoodBase.MCPFixtures.Server` with `put_mcp_server/1`.

  Only for `async: false` tests.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias GoodBase.MCP.Policy

  @doc """
  Merges `opts` into the `GoodBase.MCP` env, restoring env and the stored
  `GoodBase.MCP.Policy.rules/0` on exit. The running runtime is not touched.
  """
  @spec put_mcp_env(keyword()) :: :ok
  def put_mcp_env(opts) do
    original = Application.fetch_env(:goodbase, GoodBase.MCP)
    original_rules = Policy.rules()

    on_exit(fn ->
      restore_env(original)
      Policy.store(original_rules)
    end)

    merge_env(opts)
  end

  @doc """
  Serves `server` from the running app: sets `server:` in the `GoodBase.MCP`
  env and restarts `GoodBase.MCP.Supervisor`, which validates the server,
  stores its rules and starts the runtime on it. On exit the env is restored
  and the supervisor restarted again on the configured server.
  """
  @spec put_mcp_server(module()) :: :ok
  def put_mcp_server(server) when is_atom(server) do
    original = Application.fetch_env(:goodbase, GoodBase.MCP)

    on_exit(fn ->
      restore_env(original)
      restart_mcp_supervisor()
    end)

    merge_env(server: server)
    restart_mcp_supervisor()
  end

  defp restart_mcp_supervisor do
    :ok = Supervisor.terminate_child(GoodBase.Supervisor, GoodBase.MCP.Supervisor)
    {:ok, _pid} = Supervisor.restart_child(GoodBase.Supervisor, GoodBase.MCP.Supervisor)
    :ok
  end

  defp merge_env(opts) do
    current = Application.get_env(:goodbase, GoodBase.MCP, [])
    Application.put_env(:goodbase, GoodBase.MCP, Keyword.merge(current, opts))
  end

  defp restore_env({:ok, value}), do: Application.put_env(:goodbase, GoodBase.MCP, value)
  defp restore_env(:error), do: Application.delete_env(:goodbase, GoodBase.MCP)
end

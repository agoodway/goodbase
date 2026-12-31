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
  Merges `opts` into the `GoodBase.MCP` env, restoring env and stored
  `GoodBase.MCP.Policy` rules on exit. The running runtime is not touched.
  """
  @spec put_mcp_env(keyword()) :: :ok
  def put_mcp_env(opts) do
    original = Application.fetch_env(:goodbase, GoodBase.MCP)
    original_account_rules = Policy.rules(:account)
    original_admin_rules = :persistent_term.get({Policy, :admin_rules}, :missing)

    on_exit(fn ->
      restore_env(original)
      Policy.store(original_account_rules, :account)
      restore_admin_rules(original_admin_rules)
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
    put_mcp_servers(server: server)
  end

  @doc """
  Removes any configured `server:`, so the running app serves the default one
  even in a product that sets its own, restarting and restoring as
  `put_mcp_server/1` does.
  """
  @spec delete_mcp_server() :: :ok
  def delete_mcp_server do
    put_mcp_servers([])
    config = Application.get_env(:goodbase, GoodBase.MCP, [])
    Application.put_env(:goodbase, GoodBase.MCP, Keyword.delete(config, :server))
    restart_mcp_supervisor()
  end

  @doc """
  Serves `admin_server` (or disables admin MCP when `nil`) from the running
  app, restarting `GoodBase.MCP.Supervisor` and restoring on exit.
  """
  @spec put_admin_mcp_server(module() | nil) :: :ok
  def put_admin_mcp_server(admin_server) when is_atom(admin_server) do
    put_mcp_servers(admin_server: admin_server)
  end

  @doc """
  Serves the Agent Skills under `dir` (`skills:` in the `GoodBase.MCP` env),
  restarting `GoodBase.MCP.Supervisor` as `put_mcp_server/1` does.
  """
  @spec put_mcp_skills(Path.t()) :: :ok
  def put_mcp_skills(dir) when is_binary(dir), do: put_mcp_servers(skills: dir)

  @doc """
  Registers extra `GoodBase.MCP.Tools` components (`components:` in the
  `GoodBase.MCP` env) and restarts `GoodBase.MCP.Supervisor`.
  """
  @spec put_mcp_components([module()]) :: :ok
  def put_mcp_components(components) when is_list(components),
    do: put_mcp_servers(components: components)

  @doc """
  Mounts only `extra` beside the server: sets `:extra_mcp_components` on
  `:goodbase`, clears the `components:` a product may configure, and restarts
  `GoodBase.MCP.Supervisor`, restoring all of them on exit.
  """
  @spec put_extra_mcp_components(keyword()) :: :ok
  def put_extra_mcp_components(extra) when is_list(extra) do
    put_mcp_components([])
    original = Application.fetch_env(:goodbase, :extra_mcp_components)

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:goodbase, :extra_mcp_components, value)
        :error -> Application.delete_env(:goodbase, :extra_mcp_components)
      end

      restart_mcp_supervisor()
    end)

    Application.put_env(:goodbase, :extra_mcp_components, extra)
    restart_mcp_supervisor()
  end

  @doc """
  Merges `opts` (such as `server:` and/or `admin_server:`) into the
  `GoodBase.MCP` env and restarts `GoodBase.MCP.Supervisor`, restoring on exit.
  """
  @spec put_mcp_servers(keyword()) :: :ok
  def put_mcp_servers(opts) when is_list(opts) do
    original = Application.fetch_env(:goodbase, GoodBase.MCP)

    on_exit(fn ->
      restore_env(original)
      restart_mcp_supervisor()
    end)

    merge_env(opts)
    restart_mcp_supervisor()
  end

  defp restore_admin_rules(:missing), do: Policy.clear(:admin)
  defp restore_admin_rules(rules), do: Policy.store(rules, :admin)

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

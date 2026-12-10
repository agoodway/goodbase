defmodule GoodBase.MCP.Supervisor do
  @moduledoc """
  Supervises what the MCP endpoint needs: the Arbor runtime behind the mounted
  HTTP transport.

  On start it builds the configured server's access rules with
  `GoodBase.MCP.Policy.build/1` and stores them for `GoodBase.MCP.Policy.rules/0`.
  An invalid server stops the app from booting.
  """

  use Supervisor

  alias GoodBase.MCP
  alias GoodBase.MCP.Policy

  @doc "Starts the supervisor."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    server = MCP.server()

    case Policy.build(server, :account) do
      {:ok, rules} -> Policy.store(rules, :account)
      {:error, reason} -> raise ArgumentError, invalid_server_message(:server, server, reason)
    end

    children = [runtime_child(MCP.Runtime, server)] ++ admin_children()

    Supervisor.init(children, strategy: :one_for_one)
  end

  defp admin_children do
    case MCP.admin_server() do
      nil ->
        Policy.clear(:admin)
        []

      admin_server ->
        case Policy.build(admin_server, :admin) do
          {:ok, rules} ->
            Policy.store(rules, :admin)
            [runtime_child(MCP.AdminRuntime, admin_server)]

          {:error, reason} ->
            raise ArgumentError, invalid_server_message(:admin_server, admin_server, reason)
        end
    end
  end

  defp runtime_child(name, handler) do
    Supervisor.child_spec(
      {Arbor.MCP.Server.Runtime,
       name: name,
       transport: :mounted_http,
       handler: handler,
       handler_args: [],
       request_timeout_ms: 30_000,
       services: [replay_cache: []]},
      id: name
    )
  end

  defp invalid_server_message(key, server, reason) do
    "invalid MCP server #{inspect(server)} (set by `config :goodbase, GoodBase.MCP, #{key}:`): " <>
      reason
  end
end

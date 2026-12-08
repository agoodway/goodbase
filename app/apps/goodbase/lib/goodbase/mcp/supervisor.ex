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

    case Policy.build(server) do
      {:ok, rules} -> Policy.store(rules)
      {:error, reason} -> raise ArgumentError, invalid_server_message(server, reason)
    end

    children = [
      {Arbor.MCP.Server.Runtime,
       name: MCP.Runtime,
       transport: :mounted_http,
       handler: server,
       handler_args: [],
       request_timeout_ms: 30_000,
       services: [replay_cache: []]}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end

  defp invalid_server_message(server, reason) do
    "invalid MCP server #{inspect(server)} (set by `config :goodbase, GoodBase.MCP, server:`): " <>
      reason
  end
end

defmodule GoodBase.RuntimeWeb.ProductionController do
  @moduledoc "Authenticated production reads on the boot pinned at ingress."
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBase.Runtime.Production.Reads
  alias GoodBase.RuntimeWeb.Schemas

  tags(["Runtime"])

  access(:nodes, scope: :read, permission: "runtime:inspect", service_account: false)
  access(:observations, scope: :read, permission: "runtime:inspect", service_account: false)
  access(:observation, scope: :read, permission: "runtime:inspect", service_account: false)
  access(:incidents, scope: :read, permission: "runtime:incidents", service_account: false)
  access(:incident, scope: :read, permission: "runtime:incidents", service_account: false)

  operation(:nodes, Schemas.operation(:nodes, "List reachable Runtime nodes"))

  operation(
    :observations,
    Schemas.operation(:observations, "List recent observations on one node")
  )

  operation(:observation, Schemas.operation(:observation, "Read one sealed observation"))
  operation(:incidents, Schemas.operation(:incidents, "List sealed production incidents"))
  operation(:incident, Schemas.operation(:incident, "Read one sealed incident"))

  @doc "Discover eligible Runtime nodes for the authenticated tenant."
  @spec nodes(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def nodes(conn, _params), do: read(conn, :nodes)

  @doc "List sealed observations on the selected boot."
  @spec observations(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def observations(conn, _params), do: read(conn, :observations)

  @doc "Read one sealed observation from its original boot."
  @spec observation(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def observation(conn, _params), do: read(conn, :observation)

  @doc "List retained incidents under the current tenant grant."
  @spec incidents(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def incidents(conn, _params), do: read(conn, :incidents)

  @doc "Read a retained incident and its current attachment status."
  @spec incident(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def incident(conn, _params), do: read(conn, :incident)

  defp read(conn, action) do
    {pid, %{operation: ^action} = request, args} = conn.private.runtime_read

    case Reads.read(pid, conn, request, args) do
      {:ok, status, envelope} when status in [:complete, :partial] -> json(conn, envelope)
      {:error, reason} -> error(conn, reason)
    end
  end

  @statuses %{
    invalid_request: 400,
    unauthenticated: 401,
    forbidden: 403,
    not_found: 404,
    incompatible_version: 409,
    rate_limited: 429,
    deadline: 504,
    store_unavailable: 503,
    audit_unavailable: 503,
    policy_unavailable: 503,
    node_unavailable: 503
  }

  defp error(conn, reason) do
    code = if Map.has_key?(@statuses, reason), do: reason, else: :store_unavailable
    conn = if code == :rate_limited, do: put_resp_header(conn, "retry-after", "60"), else: conn
    conn |> put_status(@statuses[code]) |> json(%{error: %{code: code}})
  end
end

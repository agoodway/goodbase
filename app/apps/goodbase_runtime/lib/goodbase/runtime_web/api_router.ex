defmodule GoodBase.RuntimeWeb.ApiRouter do
  @moduledoc "Read-only account API for a published production boot."
  use GoodBaseWeb.ApiRouter

  alias GoodBase.Runtime.Production.Audit.Ingress
  alias GoodBase.RuntimeWeb.ProductionController

  pipeline :audited do
    plug(:require_ingress)
  end

  pipeline :ledger do
    plug(:start_attempt)
  end

  scope "/api/v1/runtime/production" do
    pipe_through([:audited, :api_authenticated, :ledger])

    get("/nodes", ProductionController, :nodes, log: false)
    get("/nodes/:node/observations", ProductionController, :observations, log: false)
    get("/nodes/:node/observations/:id", ProductionController, :observation, log: false)
    get("/incidents", ProductionController, :incidents, log: false)
    get("/incidents/:id", ProductionController, :incident, log: false)
    get("/operation-examples", ProductionController, :operation_examples, log: false)
  end

  defp start_attempt(%{private: %{runtime_read: {_, request, _}}} = conn, _) do
    Ingress.call(conn, request.operation)
  end

  defp require_ingress(%{private: %{runtime_read: _}} = conn, _), do: conn
  defp require_ingress(conn, _), do: conn |> send_resp(404, "") |> halt()
end

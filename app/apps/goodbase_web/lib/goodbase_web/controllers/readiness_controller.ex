defmodule GoodBaseWeb.ReadinessController do
  @moduledoc "Read-only readiness for the schema and required runtimes of the serving release."
  use GoodBaseWeb, :controller
  alias GoodBase.Plugins.Runtime
  alias GoodBase.Release

  @doc false
  def show(conn, _) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    if Runtime.ready?() and Enum.all?(Release.repos(), &ready?/1) do
      json(conn, %{status: "ready"})
    else
      conn |> put_status(:service_unavailable) |> json(%{status: "unavailable"})
    end
  end

  defp ready?(repo) do
    %{rows: [[1]]} = repo.query!("SELECT 1", [], timeout: 1_000, log: false)

    repo
    |> Ecto.Migrator.migrations(Release.migration_paths(repo),
      skip_table_creation: true,
      migration_lock: false,
      log: false
    )
    |> Enum.all?(&match?({:up, _, _}, &1))
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end
end

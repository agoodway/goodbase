defmodule GoodBaseWeb.OauthDisconnects do
  @moduledoc "Drains committed grant retirements. Duplicate disconnects are safe."
  use GenServer
  require Logger
  alias GoodBase.Repo

  @doc "Starts the periodic recovery worker."
  def start_link(_), do: GenServer.start_link(__MODULE__, nil)

  @impl true
  def init(_) do
    :telemetry.attach(__MODULE__, [:goodbase, :oauth, :committed], &__MODULE__.committed/4, nil)
    schedule()
    {:ok, nil}
  end

  @doc "Handles the post-commit signal in the writing process."
  def committed(_, _, _, _), do: drain()

  @impl true
  def handle_info(:poll, state) do
    drain()
    schedule()
    {:noreply, state}
  end

  defp schedule, do: Process.send_after(self(), :poll, 15_000)

  @doc "Publishes one bounded batch of due disconnects."
  def drain do
    Repo.transaction(fn ->
      rows =
        Repo.query!(
          "SELECT grant_id,generation FROM oauth_api_disconnects WHERE due_at <= clock_timestamp() ORDER BY due_at LIMIT 100 FOR UPDATE SKIP LOCKED"
        ).rows

      Enum.each(rows, &publish/1)
    end)
  rescue
    DBConnection.OwnershipError -> :ok
    _ -> Logger.warning("OAuth disconnect queue unavailable")
  end

  defp publish([id, n] = params) do
    case broadcast(Ecto.UUID.load!(id), n) do
      :ok ->
        Repo.query!(
          "DELETE FROM oauth_api_disconnects WHERE grant_id=$1 AND generation=$2",
          params
        )

      _ ->
        Logger.warning("OAuth disconnect publication failed")

        Repo.query!(
          "UPDATE oauth_api_disconnects SET attempts=attempts+1,due_at=now()+interval '1 second' * power(2,least(attempts,9)) WHERE grant_id=$1 AND generation=$2",
          params
        )
    end
  end

  defp broadcast(id, n) do
    GoodBaseWeb.Endpoint.broadcast("api_socket:oauth:#{id}:#{n}", "disconnect", %{})
  rescue
    _ -> :error
  end
end

defmodule Shop.Adapter do
  @moduledoc false
  alias GoodBase.Repo
  def services, do: ["loyalty.credit", "settings.notify"]

  def call(
        %{data: %{"order_id" => order, "total_cents" => total}} = event,
        "award",
        "loyalty.credit",
        %{"order_id" => order}
      ) do
    result =
      Repo.query!(
        """
        INSERT INTO acme_loyalty.awards(account_id,order_id,event_id,effect_key,points)
        VALUES ($1,$2,$3,$4,$5) ON CONFLICT DO NOTHING
        """,
        [
          Ecto.UUID.dump!(event.account_id),
          order,
          event.id,
          "award:" <> event.id,
          div(total, 100)
        ]
      )

    if result.num_rows == 1, do: send(self(), {:points, event.account_id, div(total, 100)})
    :ok
  end

  def call(%{data: data, account_id: account}, "invited", "settings.notify", data) do
    send(__MODULE__, {:invited, account, data})
    :ok
  end

  def call(%{data: data, account_id: account}, "receipt", "settings.notify", data) do
    send(self(), {:receipt, account, data})
    :ok
  end

  def call(%{data: data}, "updated", "settings.notify", data) do
    send(Process.whereis(__MODULE__) || self(), {:settings, data})
    :ok
  end

  def call(_, _, _, _), do: {:error, :forbidden}
end

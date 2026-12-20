defmodule GoodBase.Webhooks.CDCDestination do
  @moduledoc "Accepts projected database changes through the ordinary transactional webhook API."
  import Ecto.Query
  alias GoodBase.Accounts.Account
  alias GoodBase.{Repo, Webhooks}
  alias GoodBase.Webhooks.{Catalog, CDCSource}

  @doc "Webhook gaps always require operator review."
  @spec recovery() :: :manual
  def recovery, do: :manual

  @doc "Checks source registration, type and sample against the configured projection."
  @spec validate!(map(), map()) :: :ok
  def validate!(context, %{"type" => "cdc:" <> _ = type, "fields" => fields}) do
    Catalog.validate!()
    [CDCSource] = Enum.filter(Catalog.sources(), &(&1.key() == "cdc"))
    sample = Catalog.fetch!(type).sample
    true = sample["table"] == context["table"] and sample["operation"] == context["operation"]
    true = Enum.sort(Map.keys(sample["fields"])) == Enum.sort(fields)
    :ok
  end

  @doc "Records an event and its deliveries in the caller's transaction."
  @spec deliver(map(), map()) :: :ok | {:ok, String.t()} | {:reject, atom()} | {:error, term()}
  def deliver(%{"account_id" => id, "occurred_at" => time} = change, %{
        "type" => "cdc:" <> _ = type
      }) do
    true = Repo.in_transaction?()
    {:ok, at, 0} = DateTime.from_iso8601(time)

    if Repo.one(from(a in Account, where: a.id == ^id, select: a.id, lock: "FOR KEY SHARE")) do
      case Webhooks.emit(id, type, CDCSource.data(change), occurred_at: at) do
        {:ok, nil} -> :ok
        {:ok, event} -> {:ok, event.id}
        {:error, :payload_too_large} -> {:reject, :payload_too_large}
      end
    else
      {:reject, :missing_account}
    end
  end
end

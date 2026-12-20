defmodule GoodBase.AccountProfiles.Financial do
  @moduledoc "Resolves the two independent monthly ceilings for one provider category."
  alias GoodBase.AccountProfiles.{Catalog, Decision, Resolver, Store}
  alias GoodBase.Repo

  @type snapshot :: %{
          profile_id: String.t() | nil,
          fingerprint: binary(),
          total: Decision.t(),
          category: Decision.t()
        }

  @doc "Read both decisions under the same configuration lock and primary snapshot."
  @spec snapshot(String.t(), String.t(), DateTime.t()) :: {:ok, snapshot()} | {:error, term()}
  def snapshot(id, category, %DateTime{} = at) when is_binary(category) do
    with {:ok, ^id} <- Ecto.UUID.cast(id),
         {:ok, total} <- Catalog.fetch("spending.monthly.total"),
         {:ok, sub} <- Catalog.fetch("spending.monthly.category." <> category) do
      Repo.transact(fn -> read(id, at, total, sub) end)
    else
      _ -> {:error, :invalid_policy}
    end
  end

  def snapshot(_, _, _), do: {:error, :invalid_policy}

  defp read(id, at, total, sub) do
    Store.lock_shared!()
    layers = Store.layers(id, at)

    with {:ok, overall} <- decide(total, layers), {:ok, specific} <- decide(sub, layers) do
      fingerprint =
        :crypto.hash(
          :sha256,
          :erlang.term_to_binary({layers.profile_id, overall, specific}, [:deterministic])
        )

      {:ok,
       %{
         profile_id: layers.profile_id,
         fingerprint: fingerprint,
         total: overall,
         category: specific
       }}
    end
  end

  defp decide(d, layers) do
    revisions = Map.get(layers.financial_revisions, d.key, [])
    expiry = Enum.find_value(revisions, &elem(&1, 2))

    revision =
      :crypto.hash(:sha256, :erlang.term_to_binary(revisions, [:deterministic]))
      |> Base.encode16()

    Resolver.decide(d, %{layers | revision: revision, next_transition: expiry})
  end
end

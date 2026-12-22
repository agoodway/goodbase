defmodule GoodBase.Payments.Supervisor do
  @moduledoc """
  Supervises node-local `goodbase_payments` services, including the Stripe
  price cache.
  """
  use Supervisor

  alias GoodBase.Payments.{Catalog, PriceCache}
  alias GoodBase.Payments.Stripe.Client

  @doc "Starts the `goodbase_payments` supervisor."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    children = [
      {PriceCache, warm_on_boot: warm_on_boot?()}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end

  defp warm_on_boot? do
    config = GoodBase.Payments.config()

    Keyword.get(config, :warm_price_cache, true) and
      Catalog.lookup_keys(config) != [] and
      is_binary(Keyword.get(Client.config(), :secret_key))
  end
end

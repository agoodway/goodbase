defmodule GoodBase.Support.FakeGoodAnalytics do
  @moduledoc "Test stand-in for `GoodAnalytics` used to verify read-only enrichment."

  @doc "Returns a fixed default workspace UUID."
  @spec default_workspace_id() :: String.t()
  def default_workspace_id, do: "00000000-0000-0000-0000-000000000000"

  @doc "Resolves a fake visitor or raises on the trigger cookie."
  @spec resolve_visitor(String.t(), map()) :: {:ok, map()} | :error
  def resolve_visitor(_workspace_id, %{anonymous_id: "raise-boom"}) do
    raise "analytics boom"
  end

  def resolve_visitor(_workspace_id, %{anonymous_id: "ga-anon-123"}) do
    {:ok,
     %{
       id: "11111111-1111-1111-1111-111111111111",
       first_landing_page: "https://example.com/pricing",
       first_referrer: "https://google.com",
       first_utm_source: "search",
       device_type: "desktop",
       country: "US"
     }}
  end

  def resolve_visitor(_workspace_id, _signals), do: :error
end

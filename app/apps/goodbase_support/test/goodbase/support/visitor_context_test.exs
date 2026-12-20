defmodule GoodBase.Support.VisitorContextTest do
  use ExUnit.Case, async: false

  alias GoodBase.Support.FakeGoodAnalytics
  alias GoodBase.Support.VisitorContext
  alias GoodBase.Support.VisitorContext.GoodAnalytics, as: GAAdapter

  setup do
    prev_ctx = Application.fetch_env(:goodbase_support, :visitor_context)
    prev_mod = Application.fetch_env(:goodbase_support, :good_analytics_module)

    on_exit(fn ->
      restore(:visitor_context, prev_ctx)
      restore(:good_analytics_module, prev_mod)
    end)

    :ok
  end

  defp restore(key, {:ok, val}), do: Application.put_env(:goodbase_support, key, val)
  defp restore(key, :error), do: Application.delete_env(:goodbase_support, key)

  test "returns :skip when GoodAnalytics is not loaded" do
    Application.put_env(:goodbase_support, :good_analytics_module, NonExistent.GoodAnalytics)
    assert :skip == GAAdapter.fetch(%{cookies: %{"_ga_anon" => "abc"}, user: nil, account: nil})
  end

  test "extracts visitor journey context when GoodAnalytics is available" do
    Application.put_env(:goodbase_support, :visitor_context, GAAdapter)
    Application.put_env(:goodbase_support, :good_analytics_module, FakeGoodAnalytics)

    assert {:ok,
            %{
              ga_visitor_id: "11111111-1111-1111-1111-111111111111",
              context: %{
                "landing_page" => "https://example.com/pricing",
                "referrer" => "https://google.com",
                "utm_source" => "search",
                "device" => "desktop",
                "country" => "US"
              }
            }} ==
             VisitorContext.fetch(%{
               cookies: %{"_ga_anon" => "ga-anon-123"},
               user: nil,
               account: nil
             })
  end

  test "rescues exceptions from GoodAnalytics and returns :skip" do
    Application.put_env(:goodbase_support, :good_analytics_module, FakeGoodAnalytics)

    assert :skip ==
             GAAdapter.fetch(%{
               cookies: %{"_ga_anon" => "raise-boom"},
               user: nil,
               account: nil
             })
  end
end

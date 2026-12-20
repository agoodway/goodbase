defmodule GoodBaseWeb.LiveFilterParamsTest do
  use ExUnit.Case, async: true

  alias GoodBaseWeb.LiveFilterParams

  describe "string_params/1" do
    test "keeps only string values" do
      assert LiveFilterParams.string_params(%{"q" => "a", "x" => ["b"], "y" => %{}}) ==
               %{"q" => "a"}
    end
  end

  describe "offered_filters/1" do
    defp config(opts) do
      LiveFilter.text(
        :name,
        Keyword.merge([operators: [:eq], default_operator: :eq], opts)
      )
    end

    test "keeps a filter whose operator is offered" do
      filter = LiveFilter.Filter.new(config([]), :eq, "a")
      assert LiveFilterParams.offered_filters([filter]) == [filter]
    end

    test "drops a filter whose operator is not offered" do
      filter = LiveFilter.Filter.new(config([]), :ilike, "a")
      assert LiveFilterParams.offered_filters([filter]) == []
    end

    test "replaces an unoffered always-on filter with its default" do
      config = config(always_on: true)
      filter = LiveFilter.Filter.new(config, :ilike, "a")

      assert LiveFilterParams.offered_filters([filter]) == [LiveFilter.Filter.new(config)]
    end
  end
end

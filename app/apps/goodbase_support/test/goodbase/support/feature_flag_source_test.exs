defmodule GoodBase.Support.FeatureFlagSourceTest do
  use ExUnit.Case, async: false

  alias GoodBase.FeatureFlags.{Catalog, Definition}
  alias GoodBase.Support.FeatureFlagSource

  setup do
    prev = Application.get_env(:goodbase_support, :bot_feature_flag)

    on_exit(fn ->
      case prev do
        nil -> Application.delete_env(:goodbase_support, :bot_feature_flag)
        val -> Application.put_env(:goodbase_support, :bot_feature_flag, val)
      end
    end)

    :ok
  end

  test "returns [] when :bot_feature_flag is nil or boolean" do
    Application.delete_env(:goodbase_support, :bot_feature_flag)
    assert FeatureFlagSource.flags() == []

    for bool <- [false, true] do
      Application.put_env(:goodbase_support, :bot_feature_flag, bool)
      assert FeatureFlagSource.flags() == []
    end
  end

  test "returns a valid Definition when :bot_feature_flag is configured as atom or string" do
    Application.put_env(:goodbase_support, :bot_feature_flag, :support_bot)

    assert [
             %Definition{
               name: "support_bot",
               description: description,
               owner: "support"
             }
           ] = FeatureFlagSource.flags()

    assert description =~ "support bot"
    assert FeatureFlagSource in Catalog.sources()
    assert :ok == Catalog.validate!()

    assert {:ok, %Definition{name: "support_bot", source: "Support"}} =
             Catalog.fetch(:support_bot)

    Application.put_env(:goodbase_support, :bot_feature_flag, "ai_responder")
    assert [%Definition{name: "ai_responder"}] = FeatureFlagSource.flags()
  end

  test "ignores invalid flag names cleanly" do
    Application.put_env(:goodbase_support, :bot_feature_flag, "INVALID-FLAG")
    assert FeatureFlagSource.flags() == []
  end
end

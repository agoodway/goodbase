defmodule GoodBase.FeatureTagsTest do
  use ExUnit.Case, async: false

  alias GoodBase.FeatureTags

  setup do
    original_mcp = Application.fetch_env(:goodbase, GoodBase.MCP)
    original_horde = Application.fetch_env(:goodbase, GoodBase.Horde)
    original_exclude = ExUnit.configuration()[:exclude] || []

    on_exit(fn ->
      restore_env(GoodBase.MCP, original_mcp)
      restore_env(GoodBase.Horde, original_horde)
      ExUnit.configure(exclude: original_exclude)
    end)

    :ok
  end

  test "disabled_tags/0 reflects GoodBase.MCP and GoodBase.Horde enabled switches" do
    put_enabled(GoodBase.MCP, true)
    put_enabled(GoodBase.Horde, true)
    assert FeatureTags.disabled_tags() == []

    put_enabled(GoodBase.MCP, false)
    assert FeatureTags.disabled_tags() == [:mcp]

    put_enabled(GoodBase.Horde, false)
    assert FeatureTags.disabled_tags() == [:mcp, :horde]

    put_enabled(GoodBase.MCP, true)
    assert FeatureTags.disabled_tags() == [:horde]
  end

  test "configure_exclusions/0 appends disabled tags without dropping existing exclusions" do
    ExUnit.configure(exclude: [:custom_tag])
    put_enabled(GoodBase.MCP, false)
    put_enabled(GoodBase.Horde, false)

    assert :ok = FeatureTags.configure_exclusions()
    assert :ok = FeatureTags.configure_exclusions()

    assert ExUnit.configuration()[:exclude] == [:custom_tag, :mcp, :horde]
  end

  defp put_enabled(key, value) do
    current = Application.get_env(:goodbase, key, [])
    Application.put_env(:goodbase, key, Keyword.put(current, :enabled, value))
  end

  defp restore_env(key, {:ok, value}), do: Application.put_env(:goodbase, key, value)
  defp restore_env(key, :error), do: Application.delete_env(:goodbase, key)
end

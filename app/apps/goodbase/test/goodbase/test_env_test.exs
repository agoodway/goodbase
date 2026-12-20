defmodule GoodBase.TestEnvTest do
  use ExUnit.Case, async: false

  alias GoodBase.TestEnv

  describe "merge_keyword_env/3" do
    test "merges flat and nested keyword lists without clobbering sibling keys" do
      key = :"test_env_merge_#{System.unique_integer([:positive])}"
      TestEnv.put_env_on_exit(:goodbase, key, sibling: :keep, nested: [a: 1, b: 2])

      assert :ok = TestEnv.merge_keyword_env(:goodbase, key, added: :ok, nested: [b: 20, c: 3])

      merged = Application.get_env(:goodbase, key)
      assert merged[:sibling] == :keep
      assert merged[:added] == :ok
      assert merged[:nested][:a] == 1
      assert merged[:nested][:b] == 20
      assert merged[:nested][:c] == 3
    end

    test "replaces a previously unset key cleanly" do
      key = :"test_env_unset_#{System.unique_integer([:positive])}"
      on_exit(fn -> Application.delete_env(:goodbase, key) end)

      assert :ok = TestEnv.merge_keyword_env(:goodbase, key, analytics: :enabled)
      assert Application.get_env(:goodbase, key) == [analytics: :enabled]
    end
  end

  describe "put_env_on_exit/3" do
    test "sets env for the current test and restores or deletes it when the test exits" do
      existing_key = :"test_env_existing_#{System.unique_integer([:positive])}"
      unset_key = :"test_env_new_#{System.unique_integer([:positive])}"

      Application.put_env(:goodbase, existing_key, :original)

      # Register an outer on_exit BEFORE put_env_on_exit so it runs AFTER
      # put_env_on_exit's LIFO callback and verifies restoration.
      on_exit(fn ->
        assert Application.fetch_env(:goodbase, existing_key) == {:ok, :original}
        assert Application.fetch_env(:goodbase, unset_key) == :error
        Application.delete_env(:goodbase, existing_key)
      end)

      assert :ok = TestEnv.put_env_on_exit(:goodbase, existing_key, :temporary)
      assert :ok = TestEnv.put_env_on_exit(:goodbase, unset_key, :created)

      assert Application.get_env(:goodbase, existing_key) == :temporary
      assert Application.get_env(:goodbase, unset_key) == :created
    end
  end
end

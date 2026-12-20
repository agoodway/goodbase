defmodule GoodBase.Runtime.Observation.Views.TabTagTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Observation.Views.TabTag

  @tag_value "_v8AESIzRFVmd4iZqrvM3Q"
  @secret :binary.copy(<<1>>, 32)

  test "the browser fixture and CLI selector agree only in the same epoch" do
    params = %{"_gb_tab" => @tag_value, "_csrf_token" => "private"}
    assert {:ok, key} = TabTag.from_connect_params(params, @secret)
    assert byte_size(key) == 32
    assert TabTag.digest(@tag_value, @secret) == {:ok, key}
    assert {:ok, other} = TabTag.digest(@tag_value, :binary.copy(<<2>>, 32))
    refute other == key
    assert TabTag.from_connect_params(Map.delete(params, "_gb_tab"), @secret) == :error
  end

  test "rejects padding, noncanonical low bits and malformed inputs without echoing them" do
    alias_tag = String.replace_suffix(@tag_value, "Q", "R")

    for tag <- [
          nil,
          42,
          %{},
          [@tag_value],
          alias_tag,
          @tag_value <> "==",
          :binary.copy(<<255>>, 22)
        ] do
      assert TabTag.from_connect_params(%{"_gb_tab" => tag}, @secret) == :error
      assert TabTag.digest(tag, @secret) == :error
    end
  end
end

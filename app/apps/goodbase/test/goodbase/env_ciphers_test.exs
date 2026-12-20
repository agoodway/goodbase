defmodule GoodBase.EnvCiphersTest do
  use ExUnit.Case, async: false

  alias GoodBase.EnvCiphers

  @env "ENV_CIPHERS_TEST"
  @previous "ENV_CIPHERS_TEST_PREVIOUS"

  setup do
    saved = {System.get_env(@env), System.get_env(@previous)}
    System.delete_env(@env)
    System.delete_env(@previous)

    on_exit(fn ->
      {main, previous} = saved
      restore(@env, main)
      restore(@previous, previous)
    end)
  end

  defp restore(name, nil), do: System.delete_env(name)
  defp restore(name, value), do: System.put_env(name, value)

  test "builds the default cipher with a pinned tag, trimming the value" do
    System.put_env(@env, " #{Base.encode64(<<0::256>>)}\n")

    assert EnvCiphers.fetch(@env, @previous) ==
             {:ok,
              [
                default:
                  {Cloak.Ciphers.AES.GCM, tag: "AES.GCM.66687aad", key: <<0::256>>, iv_length: 12}
              ]}
  end

  test "an unset or blank main variable is :error" do
    assert EnvCiphers.fetch(@env, @previous) == :error
    System.put_env(@env, "  \n")
    assert EnvCiphers.fetch(@env, @previous) == :error
  end

  test "adds the previous key second with its own tag" do
    System.put_env(@env, Base.encode64(<<0::256>>))
    System.put_env(@previous, Base.encode64(<<1::256>>))

    assert {:ok, [default: {_, default}, previous: {Cloak.Ciphers.AES.GCM, previous}]} =
             EnvCiphers.fetch(@env, @previous)

    assert previous[:key] == <<1::256>>
    assert previous[:iv_length] == 12
    assert previous[:tag] =~ ~r/\AAES\.GCM\.[0-9a-f]{8}\z/
    refute previous[:tag] == default[:tag]
  end

  test "a blank previous key is ignored" do
    System.put_env(@env, Base.encode64(<<0::256>>))
    System.put_env(@previous, " ")
    assert {:ok, [default: _]} = EnvCiphers.fetch(@env, @previous)
  end

  test "a wrong-sized key raises without echoing the value" do
    value = Base.encode64(<<7::128>>)
    System.put_env(@env, value)

    error = assert_raise RuntimeError, fn -> EnvCiphers.fetch(@env, @previous) end

    assert error.message ==
             "ENV_CIPHERS_TEST must be a base64-encoded 32-byte value (`openssl rand -base64 32`)."

    refute error.message =~ value
  end

  test "an invalid previous key raises naming the previous variable" do
    System.put_env(@env, Base.encode64(<<0::256>>))
    System.put_env(@previous, "not base64!")

    assert_raise RuntimeError, ~r/\AENV_CIPHERS_TEST_PREVIOUS must be/, fn ->
      EnvCiphers.fetch(@env, @previous)
    end
  end
end

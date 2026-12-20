defmodule GoodBase.AccountProfiles.InputTest do
  use ExUnit.Case, async: true
  alias GoodBase.AccountProfiles.{Command, Input, Query}

  test "normalizes external commands and rejects malformed changes" do
    params = %{
      "action" => "set_temporary",
      "expires_at" => "2030-01-01T01:00:00+01:00",
      "value" => false
    }

    assert {:ok, %Command{expires_at: ~U[2030-01-01 00:00:00Z], value: false}} =
             Input.command(params)

    for bad <- [
          %{"expires_at" => "yesterday"},
          %{"account_id" => "x"},
          %{"account_ids" => []},
          %{"page" => 0},
          %{"unexpected" => "x"},
          %{"internal" => 1}
        ] do
      assert {:error, _} = Input.command(Map.merge(params, bad))
    end

    assert {:ok, %Query{page: 2}} = Input.query(%{"action" => "list", "page" => "2"})
    assert {:error, _} = Input.query(%{"action" => "delete"})
  end
end

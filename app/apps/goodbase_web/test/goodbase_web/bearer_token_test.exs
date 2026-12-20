defmodule GoodBaseWeb.BearerTokenTest do
  use ExUnit.Case, async: true

  alias GoodBaseWeb.BearerToken

  for {headers, expected} <- [
        {[], :missing},
        {["Bearer abc"], {:ok, "abc"}},
        {["bEaReR  abc "], {:ok, "abc"}},
        {["Bearer "], :invalid},
        {["Bearer    "], :invalid},
        {["Bearer"], :invalid},
        {[""], :invalid},
        {["Basic abc"], :invalid},
        {["Bearer a", "Bearer b"], :invalid}
      ] do
    test "fetch/1 returns #{inspect(expected)} for #{inspect(headers)}" do
      headers = Enum.map(unquote(headers), &{"authorization", &1})
      conn = %{Plug.Test.conn(:get, "/") | req_headers: headers}

      assert BearerToken.fetch(conn) == unquote(Macro.escape(expected))
    end
  end
end

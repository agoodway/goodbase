defmodule GoodBase.DebugLog.SanitizerTest do
  use ExUnit.Case, async: true

  alias GoodBase.Credentials.Token
  alias GoodBase.DebugLog.Sanitizer

  defmodule Plain do
    defstruct [:name, :owner]
  end

  defmodule BrokenError do
    defexception [:field]

    @impl true
    def message(_error), do: raise("no message")
  end

  describe "maps and keyword lists" do
    test "a map gets string keys and recursed values" do
      assert Sanitizer.sanitize(%{:a => %{b: :c}, "d" => 1, {:e, 1} => 2, 3 => 4}, []) ==
               %{"a" => %{"b" => "c"}, "d" => 1, "{:e, 1}" => 2, "3" => 4}
    end

    test "a keyword list becomes a map" do
      assert Sanitizer.sanitize([a: 1, b: [c: 2]], []) == %{"a" => 1, "b" => %{"c" => 2}}
    end

    test "an empty list stays a list" do
      assert Sanitizer.sanitize([], []) == []
    end
  end

  describe "redaction" do
    test "issued secrets are removed from any string, also when nested or cut" do
      for prefix <- ["sk_sa_", "sk_adm_", "gbsa_sec_"] do
        token = Token.generate(prefix)

        assert Sanitizer.sanitize(token, []) == "[REDACTED]"

        assert Sanitizer.sanitize(%{note: ["Bearer " <> token]}, []) ==
                 %{"note" => ["Bearer [REDACTED]"]}

        long = String.duplicate("a", 4_070) <> " " <> token
        refute Sanitizer.sanitize(long, []) =~ binary_part(token, 0, byte_size(prefix) + 10)
        refute inspect(Sanitizer.sanitize({:error, token}, [])) =~ token
        refute inspect(Sanitizer.sanitize(%{token => 1}, [])) =~ token
      end
    end

    test "issued secrets are removed from text that is not UTF-8" do
      for prefix <- ["sk_sa_", "sk_adm_", "gbsa_sec_"],
          token = Token.generate(prefix),
          padding <- ["", String.duplicate(<<255>>, 5_000)] do
        logged = Sanitizer.sanitize(<<255>> <> token <> padding, [])
        random = binary_part(token, byte_size(prefix), 10)

        refute logged =~ random
        refute logged =~ random |> :binary.bin_to_list() |> Enum.join(", ")
      end
    end

    test "the default keys cover credentials" do
      keys = GoodBase.DebugLog.Registry.redact_keys()

      for key <- ~w(secret secret_hash client_secret api_key authorization) do
        assert Sanitizer.sanitize(%{key => "x"}, keys) == %{key => "[REDACTED]"}
      end
    end

    test "redaction is case-insensitive and by substring" do
      assert %{"Authorization" => "[REDACTED]", "user_api_key" => "[REDACTED]", "name" => "a"} =
               Sanitizer.sanitize(
                 %{"Authorization" => "Bearer x", user_api_key: "k", name: "a"},
                 ["authorization", "api_key"]
               )
    end

    test "a redacted key hides nested structure" do
      assert %{"session" => "[REDACTED]"} =
               Sanitizer.sanitize(%{session: %{user: %{id: 1}}}, ["session"])
    end

    test "keyword list keys are redacted too" do
      assert Sanitizer.sanitize([password: "x", ok: 1], ["password"]) ==
               %{"password" => "[REDACTED]", "ok" => 1}
    end

    test "nested keys are redacted" do
      assert Sanitizer.sanitize(%{a: [%{token: "t"}]}, ["token"]) ==
               %{"a" => [%{"token" => "[REDACTED]"}]}
    end
  end

  describe "redaction of header-style pairs and key spellings" do
    test "a two-element tuple with a redacted key hides its value" do
      headers = [{"authorization", "Bearer SECRET"}, {"cookie", "sid=SECRET"}, {"accept", "*/*"}]

      assert Sanitizer.sanitize(%{headers: headers}, ["authorization", "cookie"]) ==
               %{
                 "headers" => [
                   ["authorization", "[REDACTED]"],
                   ["cookie", "[REDACTED]"],
                   ["accept", "*/*"]
                 ]
               }

      assert Sanitizer.sanitize({:token, "t"}, ["token"]) == ["token", "[REDACTED]"]
    end

    test "hyphens and underscores are ignored when matching keys" do
      assert Sanitizer.sanitize(
               %{"X-Api-Key" => "k", "apikey" => "k", "API_KEY" => "k", "api" => "ok"},
               ["api_key"]
             ) ==
               %{
                 "X-Api-Key" => "[REDACTED]",
                 "apikey" => "[REDACTED]",
                 "API_KEY" => "[REDACTED]",
                 "api" => "ok"
               }
    end
  end

  describe "total size" do
    defp leaves(value) when is_map(value), do: value |> Map.values() |> leaves()
    defp leaves(value) when is_list(value), do: value |> Enum.map(&leaves/1) |> Enum.sum()
    defp leaves(_value), do: 1

    test "a huge map is cut with a marker" do
      huge = Map.new(1..300_000, &{&1, &1})
      result = Sanitizer.sanitize(huge, [])

      assert map_size(result) <= 10_001
      assert result["[TRUNCATED]"] == true
    end

    test "wide nesting is cut once the whole value is large" do
      wide = List.duplicate(List.duplicate(List.duplicate("x", 100), 100), 100)
      result = Sanitizer.sanitize(wide, [])

      assert leaves(result) <= 11_000
      assert {:ok, _json} = Jason.encode(result)
    end

    test "an ordinary value is not cut" do
      value = %{"rows" => for(i <- 1..50, do: %{"id" => i, "tags" => ["a", "b"]})}
      assert Sanitizer.sanitize(value, []) == value
    end

    test "a huge invalid binary is inspected from its start only" do
      result = Sanitizer.sanitize(:binary.copy(<<255>>, 5_000_000), [])
      assert byte_size(result) < 30_000
      assert String.starts_with?(result, "<<255, 255")
    end
  end

  describe "structs" do
    test "a conn and a socket become placeholders" do
      assert Sanitizer.sanitize(%{__struct__: Plug.Conn, assigns: %{secret: 1}}, []) ==
               "[Plug.Conn]"

      assert Sanitizer.sanitize(%{__struct__: Phoenix.LiveView.Socket, assigns: %{}}, []) ==
               "[Phoenix.LiveView.Socket]"
    end

    test "an exception becomes its module and message" do
      assert Sanitizer.sanitize(%RuntimeError{message: "boom"}, []) ==
               %{"exception" => "RuntimeError", "message" => "boom"}
    end

    test "an exception whose message/1 raises still converts" do
      assert %{"exception" => "GoodBase.DebugLog.SanitizerTest.BrokenError", "message" => message} =
               Sanitizer.sanitize(%BrokenError{field: 1}, [])

      assert is_binary(message)
    end

    test "date, time, decimal and URI structs become strings" do
      assert Sanitizer.sanitize(~U[2026-12-02 14:03:11Z], []) == "2026-12-02 14:03:11Z"
      assert Sanitizer.sanitize(~N[2026-12-02 14:03:11], []) == "2026-12-02 14:03:11"
      assert Sanitizer.sanitize(~D[2026-12-02], []) == "2026-12-02"
      assert Sanitizer.sanitize(~T[14:03:11], []) == "14:03:11"
      assert Sanitizer.sanitize(Decimal.new("1.50"), []) == "1.50"

      assert Sanitizer.sanitize(URI.parse("https://example.com/a?b=1"), []) ==
               "https://example.com/a?b=1"
    end

    test "another struct becomes its map form with the module name" do
      assert Sanitizer.sanitize(%Plain{name: "a", owner: self()}, []) ==
               %{
                 "__struct__" => "GoodBase.DebugLog.SanitizerTest.Plain",
                 "name" => "a",
                 "owner" => inspect(self())
               }
    end

    test "a struct's fields are redacted by key" do
      assert %{"name" => "[REDACTED]"} = Sanitizer.sanitize(%Plain{name: "a"}, ["name"])
    end
  end

  describe "other terms" do
    test "a tuple becomes a list" do
      assert Sanitizer.sanitize({:ok, {1, "a"}}, []) == ["ok", [1, "a"]]
    end

    test "pids, refs, ports and functions are inspected" do
      ref = make_ref()
      port = Port.list() |> hd()
      fun = &is_nil/1

      assert Sanitizer.sanitize(self(), []) == inspect(self())
      assert Sanitizer.sanitize(ref, []) == inspect(ref)
      assert Sanitizer.sanitize(port, []) == inspect(port)
      assert Sanitizer.sanitize(fun, []) == inspect(fun)
    end

    test "nil and booleans are kept and other atoms become strings" do
      assert Sanitizer.sanitize([nil, true, false, :stop, Enum], []) ==
               [nil, true, false, "stop", "Elixir.Enum"]
    end

    test "numbers are kept" do
      assert Sanitizer.sanitize([1, 1.5, -3], []) == [1, 1.5, -3]
    end

    test "a binary that is not valid UTF-8 is inspected" do
      assert Sanitizer.sanitize(<<255, 254>>, []) == "<<255, 254>>"
    end

    test "a bitstring that is not a binary is inspected" do
      assert Sanitizer.sanitize(<<1::3>>, []) == "<<1::size(3)>>"
    end

    test "an improper list is inspected" do
      assert Sanitizer.sanitize([1 | 2], []) == "[1 | 2]"
    end
  end

  describe "bounds" do
    test "a string over 4096 bytes is cut and marked" do
      assert Sanitizer.sanitize(String.duplicate("a", 5000), []) ==
               String.duplicate("a", 4096) <> "[TRUNCATED]"

      assert Sanitizer.sanitize(String.duplicate("a", 4096), []) == String.duplicate("a", 4096)
    end

    test "a long string is cut on a character boundary" do
      # "é" is two bytes, so byte 4096 falls inside a character.
      result = Sanitizer.sanitize("a" <> String.duplicate("é", 3000), [])

      assert String.valid?(result)
      assert result == "a" <> String.duplicate("é", 2047) <> "[TRUNCATED]"
    end

    test "a list over 100 items keeps the first 100 and a marker" do
      assert Sanitizer.sanitize(Enum.to_list(1..150), []) ==
               Enum.to_list(1..100) ++ ["[TRUNCATED]"]

      assert Sanitizer.sanitize(Enum.to_list(1..100), []) == Enum.to_list(1..100)
    end

    test "nesting deeper than 8 is replaced" do
      nested = Enum.reduce(1..12, "leaf", fn _i, acc -> %{"n" => acc} end)
      result = Sanitizer.sanitize(nested, [])

      assert get_in(result, List.duplicate("n", 8)) == "[DEPTH]"
      assert get_in(result, List.duplicate("n", 7)) == %{"n" => "[DEPTH]"}
    end

    test "nesting of exactly 8 is kept" do
      nested = Enum.reduce(1..8, "leaf", fn _i, acc -> %{"n" => acc} end)
      assert get_in(Sanitizer.sanitize(nested, []), List.duplicate("n", 8)) == "leaf"
    end

    test "U+0000 is stripped from strings and keys" do
      assert Sanitizer.sanitize(%{"a\0b" => "c\0d"}, []) == %{"ab" => "cd"}
    end
  end

  test "any term encodes" do
    for term <- [<<255, 254>>, [1 | 2], %{{:a, 1} => self()}, make_ref(), &is_nil/1, "a\0b"] do
      assert {:ok, _} = term |> Sanitizer.sanitize([]) |> Jason.encode()
    end
  end

  test "a map with a non-UTF-8 key encodes" do
    assert {:ok, _} = %{<<255>> => 1} |> Sanitizer.sanitize([]) |> Jason.encode()
  end
end

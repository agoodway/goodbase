defmodule GoodBase.Runtime.Contract.FrameTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Contract.Frame

  @root Path.expand("../../../fixtures/wire", __DIR__)

  defp bytes(name), do: File.read!(Path.join(@root, name <> ".json"))
  defp frame(body), do: <<byte_size(body)::32, body::binary>>

  for {direction, cap, folder, name} <- [
        {:request, 4096, "requests", "hello"},
        {:response, 65_536, "responses", "component"}
      ] do
    @direction direction
    @cap cap
    @folder folder
    @name name

    test "#{direction} body fits exactly, with header excluded and envelope included" do
      body = bytes(@folder <> "/at_limit")
      oversized = bytes("invalid/oversized_#{@direction}")
      expected = Jason.decode!(bytes(@folder <> "/" <> @name))

      assert byte_size(body) == @cap
      assert byte_size(oversized) == @cap + 1
      assert Jason.decode!(oversized) == expected
      assert {:ok, @cap} = Frame.body_length(@direction, <<@cap::32>>)
      assert {:ok, ^expected} = Frame.decode(@direction, frame(body))
      assert {:error, :protocol_error} = Frame.body_length(@direction, <<@cap + 1::32>>)
      assert {:error, :protocol_error} = Frame.decode(@direction, frame(oversized))
      assert {:error, :protocol_error} = Frame.decode_body(@direction, oversized)
    end

    test "#{direction} encoder charges the encoded size of UTF-8 and escapes" do
      skeleton = Jason.decode!(bytes(@folder <> "/" <> @name)) |> Map.put("padding", "é\n")
      pad = String.duplicate("a", @cap - byte_size(Jason.encode!(skeleton)))
      object = Map.update!(skeleton, "padding", &(&1 <> pad))
      assert {:ok, <<@cap::32, body::binary-size(@cap)>>} = Frame.encode(@direction, object)
      assert Jason.decode!(body) == object
      overflow = Map.update!(object, "padding", &(&1 <> "b"))
      reason = if @direction == :request, do: :invalid_request, else: :response_too_large
      assert {:error, ^reason} = Frame.encode(@direction, overflow)
    end

    test "all #{direction} examples decode independently of the producer" do
      for file <- Path.wildcard(Path.join([@root, @folder, "*.json"])) do
        body = File.read!(file)
        assert {:ok, object} = Frame.decode(@direction, frame(body))
        assert object == Jason.decode!(body)
        assert {:ok, encoded} = Frame.encode(@direction, object)
        assert {:ok, ^object} = Frame.decode(@direction, encoded)
      end
    end
  end

  test "length is checked before a body read, and the decoder accepts only a single whole frame" do
    for header <- [<<>>, <<0>>, <<0::32>>, <<2::little-32>>, <<0xFFFFFFFF::32>>, <<1::40>>] do
      assert {:error, :protocol_error} = Frame.body_length(:request, header)
    end

    for input <- [<<>>, <<0::32>>, <<3::32, "{}">>, <<1::32, "{}">>, frame("{}") <> frame("{}")] do
      assert {:error, :protocol_error} = Frame.decode(:request, input)
    end
  end

  test "duplicates are rejected after escape decoding, including inside arrays" do
    for body <- [
          bytes("invalid/duplicate"),
          ~S({"x":true,"x":false}),
          ~S({"a":[{"a":null,"\u0061":2}]})
        ] do
      assert {:error, :protocol_error} = Frame.decode_body(:request, body)
    end

    assert {:ok, %{"a" => [%{"a" => nil}]}} = Frame.decode_body(:request, ~S({"a":[{"a":null}]}))
  end

  test "malformed or non-contract JSON never escapes in a parser diagnostic" do
    for body <- [
          "",
          "null",
          "[]",
          "1",
          ~S({"n":1.0}),
          ~S({"n":1e3}),
          ~S({"n":01}),
          ~S({"n":9007199254740992}),
          ~S({"s":"\uD800"}),
          ~S({"n":NaN}),
          "{",
          "{}{}",
          "{}x",
          <<"{\"k\":\"", 255, "\"}">>,
          <<239, 187, 191, "{}">>,
          ~S({"s":") <> <<1>> <> ~S("})
        ] do
      assert {:error, :protocol_error} = Frame.decode_body(:request, body)
    end
  end

  test "container depth includes the envelope, keys and escaped braces do not add levels" do
    for {kind, max} <- [request: 8, response: 16] do
      nested = Enum.reduce(2..max, "{[\"}", fn _, inner -> [inner] end)
      object = %{"a" => nested}
      assert {:ok, ^object} = Frame.decode_body(kind, Jason.encode!(object))
      assert {:error, :protocol_error} = Frame.decode_body(kind, Jason.encode!(%{"b" => object}))
      assert {:error, :invalid_projection} = Frame.encode(kind, %{"a" => [nested]})

      assert {:error, :protocol_error} =
               Frame.decode_body(
                 kind,
                 String.duplicate(~S({"a":), max + 1) <> "0" <> String.duplicate("}", max + 1)
               )
    end
  end

  test "encoder rejects non-JSON values, atom keys, structs and unsafe integers" do
    for value <- [
          self(),
          :ok,
          1.0,
          make_ref(),
          %{"x" => <<255>>},
          [1 | :bad],
          %{a: 1},
          ~D[2026-12-13],
          -9_007_199_254_740_992
        ] do
      assert {:error, :invalid_projection} = Frame.encode(:response, %{"value" => value})
    end

    assert {:ok, _} =
             Frame.encode(:response, %{"x" => [-9_007_199_254_740_991, 9_007_199_254_740_991]})
  end
end

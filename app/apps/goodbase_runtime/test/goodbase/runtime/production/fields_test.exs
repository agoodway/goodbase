defmodule GoodBase.Runtime.Production.FieldsTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Production.Fields

  @uuid ~r/\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/
  @label ~r/\A[a-zA-Z0-9][a-zA-Z0-9_.-]*\z/
  @id ~r/\Ainc_[0-9a-f]{32}\z/

  test "scalar checks agree with their regex for every byte at every position" do
    uuid = "01234567-89ab-cdef-0123-456789abcdef"
    id = "inc_0123456789abcdef0123456789abcdef"

    for {seed, regex, check} <- [
          {uuid, @uuid, &Fields.uuid?/1},
          {"a.B-9_z", @label, &Fields.label?/1},
          {id, @id, &Fields.id?(&1, "inc_")}
        ],
        value <-
          [seed, "", seed <> "\n", seed <> "a", binary_part(seed, 1, byte_size(seed) - 1)] ++
            mutations(seed) do
      assert {value, check.(value)} == {value, Regex.match?(regex, value)}
    end
  end

  test "labels are bounded and other terms are rejected" do
    assert Fields.label?(String.duplicate("a", 96))
    refute Fields.label?(String.duplicate("a", 97))

    for value <- [nil, :label, 1, ~c"label", <<1::4>>, <<"a", 1::4>>] do
      refute Fields.uuid?(value)
      refute Fields.label?(value)
      refute Fields.id?(value, "inc_")
    end
  end

  test "bitstrings whose rounded-up byte size matches an identifier are rejected" do
    uuid = "01234567-89ab-cdef-0123-456789abcdef"
    id = "inc_0123456789abcdef0123456789abcdef"

    for bits <- 1..7 do
      refute Fields.uuid?(<<binary_part(uuid, 0, 35)::binary, 0::size(bits)>>)
      refute Fields.id?(<<binary_part(id, 0, 35)::binary, 0::size(bits)>>, "inc_")
    end
  end

  defp mutations(value) do
    for at <- 0..(byte_size(value) - 1), byte <- 0..255 do
      binary_part(value, 0, at) <>
        <<byte>> <> binary_part(value, at + 1, byte_size(value) - at - 1)
    end
  end
end

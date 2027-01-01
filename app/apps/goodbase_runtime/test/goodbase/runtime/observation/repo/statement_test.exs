defmodule GoodBase.Runtime.Observation.Repo.StatementTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Observation.Repo.Statement

  @operations ~w(SELECT INSERT UPDATE DELETE BEGIN COMMIT ROLLBACK SAVEPOINT RELEASE)

  # The grammar as regular expressions: the reference for the hand-written scanner.
  @leading ~S"\A[\x09-\x0d ]*(SELECT(?![\x09-\x0d ]*(?:;|\z))|INSERT|UPDATE|DELETE|BEGIN|COMMIT|ROLLBACK|SAVEPOINT|RELEASE)(?=[\x09-\x0d (]|;|\z)"
  @ambiguous ~S"--|/\*|\x00|;(?![\x09-\x0d ]*\z)"

  test "agrees with the reference grammar on every short fragment sequence" do
    fragments =
      ["SELECT", "sElEcT", "begin", "release", "x", "$1", "(", " ", "\v", ";"] ++
        ["-", "/", "*", <<0>>, <<0x1F>>, <<0x7F>>, "é", "🙂", <<0xC3>>, <<0xED, 0xA0, 0x80>>]

    pairs = for a <- fragments, b <- fragments, do: a <> b
    triples = for a <- pairs, b <- fragments, do: a <> b
    quads = for a <- ["SELECT", "begin", " "], b <- triples, do: a <> b

    assert_reference(fragments ++ pairs ++ triples ++ quads)
  end

  test "agrees with the reference grammar for every byte at every scan offset" do
    assert_reference(
      for byte <- 0..255,
          offset <- 0..8,
          tail <- ["", " ", "x", "-", "*", ";"],
          do: "SELECT " <> String.duplicate("x", offset) <> <<byte>> <> tail
    )

    assert_reference(
      for op <- @operations, byte <- 0..255, sql <- [<<byte>> <> op, op <> <<byte>>], do: sql
    )
  end

  test "the byte cap is inclusive and counts surrounding whitespace" do
    fits = "SELECT " <> String.duplicate("x", 16_377)
    assert byte_size(fits) == 16_384
    assert Statement.operation(fits) == "SELECT"
    assert Statement.operation(fits <> " ") == "other"
    assert Statement.operation(binary_part(fits, 0, 16_382) <> "--") == "other"
  end

  defp assert_reference(statements) do
    leading = Regex.compile!(@leading, "i")
    ambiguous = Regex.compile!(@ambiguous)

    differing =
      for sql <- statements,
          expected = reference(sql, leading, ambiguous),
          actual = Statement.operation(sql),
          actual != expected,
          do: {sql, expected, actual}

    assert differing == []
  end

  defp reference(sql, leading, ambiguous) do
    with true <- String.valid?(sql),
         [token] <- Regex.run(leading, sql, capture: :all_but_first),
         false <- Regex.match?(ambiguous, sql) do
      String.upcase(token, :ascii)
    else
      _ -> "other"
    end
  end
end

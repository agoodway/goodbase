defmodule GoodBase.Views.DefinitionTest do
  use ExUnit.Case, async: true

  alias GoodBase.Views.{Definition, Param}
  alias GoodBase.ViewsFixtures.FixturePage

  @uuid "6f0c1a52-9d3e-4b7a-8c11-2f4e5d6a7b8c"
  @types %{filters: :map, columns: {:array, :string}, sort: :string}

  defp cast(attrs, required? \\ true) do
    {%{filters: %{"status" => "eq.open"}, columns: ["name"], sort: "name.asc"}, @types}
    |> Ecto.Changeset.change()
    |> Definition.cast(FixturePage, attrs, required?)
  end

  defp valid, do: %{filters: %{"status" => "eq.open"}, columns: ~w(name owner), sort: "name.desc"}

  describe "Param" do
    test "accepts only strings of each type" do
      assert Param.valid?(:uuid, "eq." <> @uuid)
      refute Param.valid?(:uuid, @uuid)
      refute Param.valid?(:uuid, "eq.not-a-uuid")
      assert Param.valid?(:boolean, "is.false")
      refute Param.valid?(:boolean, "eq.true")
      assert Param.valid?({:order, ["name"]}, "name.desc.nullslast")
      refute Param.valid?({:order, ["name"]}, "owner.asc")
      assert Param.valid?({:integer, 1, 10}, "10")
      refute Param.valid?({:integer, 1, 10}, "11")
      refute Param.valid?({:integer, 1, nil}, "-1")
      refute Param.valid?({:pattern, ~r/\Aa+\z/}, String.duplicate("a", 601))
      refute Param.valid?(:boolean, true)
    end

    test "text counts trimmed Unicode scalar values, not bytes" do
      assert Param.valid?({:text, 500}, String.duplicate("界", 201))
      assert Param.valid?({:text, 500}, "  " <> String.duplicate("a", 500) <> "  ")
      refute Param.valid?({:text, 500}, String.duplicate("a", 501))
      refute Param.valid?({:text, 500}, "   ")
      refute Param.valid?({:text, 500}, "a" <> <<0>>)
      refute Param.valid?({:text, 500}, <<0xFF>>)
    end
  end

  describe "cast/4" do
    test "puts a valid definition" do
      changeset = cast(valid())
      assert changeset.valid?
      assert Ecto.Changeset.get_change(changeset, :columns) == ~w(name owner)
      assert Ecto.Changeset.get_change(changeset, :sort) == "name.desc"
    end

    test "takes string keys too" do
      assert cast(%{"filters" => %{}, "columns" => ["name"], "sort" => "name.asc"}).valid?
    end

    test "requires every part when required, keeps absent parts otherwise" do
      changeset = cast(%{})
      assert Enum.sort(Keyword.keys(changeset.errors)) == [:columns, :filters, :sort]

      changeset = cast(%{sort: "created.desc"}, false)
      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :columns) == ["name"]
    end

    test "refuses an unknown filter without naming it" do
      changeset = cast(%{valid() | filters: %{"secret_param" => "eq.x"}})

      assert [{"holds a filter views can't save", _}] =
               Keyword.get_values(changeset.errors, :filters)

      refute inspect(changeset.errors) =~ "secret_param"
    end

    test "refuses an invalid value, naming the filter but not the value" do
      changeset = cast(%{valid() | filters: %{"owner" => "eq.hunter2"}})
      assert {"has an invalid owner filter", opts} = changeset.errors[:filters]
      assert opts[:filter] == "owner"
      refute inspect(changeset.errors) =~ "hunter2"
    end

    test "refuses filters that are not a string map" do
      for filters <- [%{"status" => ["eq.open"]}, %{status: "eq.open"}, ["status"]] do
        assert {"must map filter names to text values", _} =
                 cast(%{valid() | filters: filters}).errors[:filters]
      end
    end

    test "checks columns" do
      for {columns, message} <- [
            {[], "must be a list of column names"},
            {"name", "must be a list of column names"},
            {[:name], "must be a list of column names"},
            {~w(name nope), "holds a column this page doesn't have"},
            {~w(name status name), "can't repeat a column"},
            {~w(status owner), "must include name"}
          ] do
        assert {^message, _} = cast(%{valid() | columns: columns}).errors[:columns],
               "for #{inspect(columns)}"
      end
    end

    test "refuses more than 20 columns before looking at them" do
      columns = List.duplicate("name", 21)

      assert {"must be at most 20 columns", _} =
               cast(%{valid() | columns: columns}).errors[:columns]
    end

    test "refuses an order the page doesn't have" do
      for sort <- ["created.asc", "name", "", 1] do
        assert {"is not an order this page has", _} = cast(%{valid() | sort: sort}).errors[:sort]
      end
    end
  end

  describe "tolerate/2" do
    test "keeps a valid definition and drops nothing" do
      assert Definition.tolerate(FixturePage, valid()) ==
               {valid(), %{filters: [], columns: [], repaired: []}}
    end

    test "drops unknown filters and values, columns and order, reporting each" do
      stored = %{
        filters: %{"status" => "eq.gone", "removed" => "eq.x", "flagged" => "is.true"},
        columns: ~w(status retired name status),
        sort: "retired.asc"
      }

      assert {definition, dropped} = Definition.tolerate(FixturePage, stored)

      assert definition == %{
               filters: %{"flagged" => "is.true"},
               columns: ~w(name status),
               sort: "name.asc"
             }

      assert dropped == %{
               filters: ["removed", "status"],
               columns: ["retired"],
               repaired: [:columns, :sort]
             }
    end

    test "loads what saving accepted, unchanged" do
      definition = %{filters: %{}, columns: ["name"], sort: "created.desc"}
      assert cast(definition).valid?

      assert Definition.tolerate(FixturePage, definition) ==
               {definition, %{filters: [], columns: [], repaired: []}}
    end

    test "survives a stored row of the wrong shapes" do
      assert {%{filters: %{}, columns: ~w(name status), sort: "name.asc"}, _dropped} =
               Definition.tolerate(FixturePage, %{filters: "x", columns: nil, sort: nil})
    end
  end

  describe "tolerate_columns/2" do
    test "puts the required column first, once" do
      assert Definition.tolerate_columns(FixturePage, ~w(owner name owner)) ==
               {~w(name owner), true}

      assert Definition.tolerate_columns(FixturePage, ~w(name owner)) == {~w(name owner), false}
    end

    test "falls back to the default columns when no known column is named" do
      assert Definition.tolerate_columns(FixturePage, ["nope", ""]) == {~w(name status), true}
      assert Definition.tolerate_columns(FixturePage, ["name"]) == {~w(name), false}
      assert Definition.tolerate_columns(FixturePage, "name") == {~w(name status), true}
    end
  end
end

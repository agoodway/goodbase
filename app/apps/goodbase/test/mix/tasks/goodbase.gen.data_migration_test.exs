defmodule Mix.Tasks.Goodbase.Gen.DataMigrationTest do
  use ExUnit.Case, async: false
  alias GoodBase.DataMigration.Catalog
  alias Mix.Tasks.Goodbase.Gen.DataMigration

  @tag :tmp_dir
  test "generates a loadable downstream module and test without overwrites", %{tmp_dir: dir} do
    app = Path.join(dir, "apps/demo")
    File.mkdir_p!(app)
    File.touch!(Path.join(app, "mix.exs"))

    File.cd!(app, fn ->
      args = ["backfill_contact_names"]

      assert ExUnit.CaptureIO.capture_io(fn -> DataMigration.run(args) end) =~
               ":extra_data_migrations"

      [source] = Path.wildcard("lib/**/*.ex")
      [test] = Path.wildcard("test/**/*_test.exs")
      [{mod, _}] = Code.compile_file(source)

      assert [%{owner: "demo", version: version}] =
               Catalog.plan!([{"demo", mod}])

      assert version > 0
      assert File.read!(test) =~ inspect(mod)
      assert_raise Mix.Error, fn -> DataMigration.run(args) end
      File.rm!(source)
      assert_raise Mix.Error, fn -> DataMigration.run(args) end
      refute File.exists?(source)
      assert_raise Mix.Error, fn -> DataMigration.run(["../escape"]) end
    end)
  end
end

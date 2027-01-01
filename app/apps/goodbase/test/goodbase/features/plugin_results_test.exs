defmodule GoodBase.Features.PluginResultsTest do
  # Loads stand-in applications, so it runs alone.
  use ExUnit.Case, async: false

  alias GoodBase.Features.{Catalog, PluginResults, Results}

  @moduletag :tmp_dir
  @commit String.duplicate("c3", 20)
  @newer String.duplicate("d4", 20)

  @unit %{
    id: "acme.dep.orders.checkout",
    name: "Place an order",
    feature: "acme.dep.orders",
    plugin: "acme.dep",
    source: "test",
    operations: [{"orders.checkout", 1}],
    routes: [],
    outcomes: %{success: "ok", invalid: "unchanged", rejected: "unchanged", cancelled: "gone"}
  }

  # A plugin's repository as git holds it: shipped code, tests and docs.
  defp plugin(dir) do
    files = %{
      "mix.exs" => "defmodule Acme.MixProject do\nend\n",
      "lib/acme.ex" => "defmodule Acme do\n  def one, do: 1\nend\n",
      "lib/acme/orders.ex" => "defmodule Acme.Orders do\nend\n",
      "priv/repo/migrations/1_orders.exs" => "# migration\n",
      "test/acme_test.exs" => "# test\n",
      "README.md" => "# Acme\n",
      ".formatter.exs" => "[]\n"
    }

    for {path, body} <- files do
      File.mkdir_p!(Path.dirname(Path.join(dir, path)))
      File.write!(Path.join(dir, path), body)
    end

    dir
  end

  defp run(results),
    do: %{commit: @commit, run_at: DateTime.utc_now(), partial: true, results: results}

  defp result(outcome, status, queries \\ nil),
    do: %{
      unit: @unit.id,
      outcome: outcome,
      status: status,
      queries: queries,
      budget: queries && 40,
      plugin: nil,
      goodbase_commit: nil
    }

  defp file(dir, results \\ [result(:success, :passed, 31)], commit \\ @commit),
    do:
      PluginResults.build(
        "acme.dep",
        [@unit],
        %{run(results) | commit: commit},
        PluginResults.fingerprint(dir)
      )

  test "the fingerprint matches across installs and changes with any shipped code", %{
    tmp_dir: tmp
  } do
    git = plugin(Path.join(tmp, "git"))
    print = PluginResults.fingerprint(git)
    assert print =~ ~r/\Asha256:[0-9a-f]{64}\z/

    # A Hex package leaves out tests and dotfiles, and its release may rewrite
    # mix.exs deps; a copy in apps/ gains build folders.
    hex = Path.join(tmp, "hex")
    File.cp_r!(git, hex)
    File.rm_rf!(Path.join(hex, "test"))
    File.rm!(Path.join(hex, ".formatter.exs"))
    File.write!(Path.join(hex, "mix.exs"), "defmodule Acme.MixProject do\n  # ~> 0.1.0\nend\n")
    copy = Path.join(tmp, "copy")
    File.cp_r!(git, copy)
    File.mkdir_p!(Path.join(copy, "_build/test/lib/acme"))
    File.write!(Path.join(copy, "_build/test/lib/acme/x.beam"), "beam")
    File.write!(Path.join(copy, "README.md"), "# Changed docs\n")
    File.write!(Path.join(copy, "test/acme_test.exs"), "# another test\n")
    PluginResults.write!(copy, file(copy))

    assert PluginResults.fingerprint(hex) == print
    assert PluginResults.fingerprint(copy) == print

    for {path, body} <- [
          {"lib/acme.ex", "defmodule Acme do\n  def one, do: 2\nend\n"},
          {"lib/acme/new.ex", "defmodule Acme.New do\nend\n"},
          {"priv/repo/migrations/1_orders.exs", "# migration, changed\n"},
          {"src/acme.erl", "-module(acme).\n"}
        ] do
      changed = Path.join(tmp, "changed")
      File.rm_rf!(changed)
      File.cp_r!(git, changed)
      File.mkdir_p!(Path.dirname(Path.join(changed, path)))
      File.write!(Path.join(changed, path), body)
      refute PluginResults.fingerprint(changed) == print, "#{path} changed the code"
    end

    # A file moved to another name is a change too.
    moved = Path.join(tmp, "moved")
    File.cp_r!(git, moved)
    File.rename!(Path.join(moved, "lib/acme/orders.ex"), Path.join(moved, "lib/acme/order.ex"))
    refute PluginResults.fingerprint(moved) == print
  end

  test "the file lists every declared outcome and reads back", %{tmp_dir: tmp} do
    dir = plugin(tmp)

    file =
      file(dir, [
        result(:success, :passed, 31),
        result(:invalid, :failed, 12),
        result(:rejected, :not_run),
        # Another plugin's shipped result is never this plugin's.
        %{result(:cancelled, :passed) | plugin: "acme.dep", goodbase_commit: @commit}
      ])

    assert Map.new(file.results, &{&1.outcome, &1.status}) == %{
             success: :passed,
             invalid: :failed,
             rejected: :skipped,
             cancelled: :no_test
           }

    path = PluginResults.write!(dir, file)
    assert path == Path.join(dir, "priv/goodbase/unit_results.json")
    assert {:ok, ^file} = PluginResults.read(dir)

    # Writing the same results again changes nothing in the committed file.
    body = File.read!(path)
    PluginResults.write!(dir, %{file | results: Enum.reverse(file.results)})
    assert File.read!(path) == body

    File.write!(path, String.replace(body, "passed", "great"))
    assert {:error, :invalid} = PluginResults.read(dir)
    File.rm!(path)
    assert {:error, :missing} = PluginResults.read(dir)
  end

  test "the committed file is out of date when the code or a result changes, not the Goodbase commit",
       %{tmp_dir: tmp} do
    dir = plugin(tmp)
    assert PluginResults.stale(dir, file(dir)) == "is missing"

    PluginResults.write!(dir, file(dir))
    assert PluginResults.stale(dir, file(dir, [result(:success, :passed, 35)], @newer)) == nil

    assert PluginResults.stale(dir, file(dir, [result(:success, :failed, 31)])) =~
             "an outcome or its result changed"

    File.write!(Path.join(dir, "lib/acme.ex"), "defmodule Acme do\n  def one, do: 2\nend\n")
    assert PluginResults.stale(dir, file(dir)) =~ "the plugin's code changed"

    assert PluginResults.stale(dir, %{file(dir) | plugin: "acme.other"}) ==
             "names acme.dep, not acme.other"

    File.write!(PluginResults.path(dir), "{}")
    assert PluginResults.stale(dir, file(dir)) == "is not a results file"
  end

  # Compiles a stand-in plugin app from `dir`, as Mix compiles a dependency.
  defp install(app, dir) do
    module = Module.concat(["PluginResultsTest", Macro.camelize(to_string(app))])
    path = Path.join(dir, "lib/installed.ex")
    File.write!(path, "defmodule #{inspect(module)} do\nend\n")
    [{^module, _}] = Code.compile_file(path)
    :ok = :application.load({:application, app, [vsn: ~c"0.1.0", modules: [module]]})

    on_exit(fn ->
      Application.unload(app)
      :code.purge(module)
      :code.delete(module)
    end)
  end

  test "a product uses a plugin's shipped results only while they match its installed code",
       %{tmp_dir: tmp} do
    root = Path.join(tmp, "umbrella")
    File.mkdir_p!(Path.join(root, "apps/acme_here"))
    File.write!(Path.join(root, "apps/acme_here/mix.exs"), "")

    matched = plugin(Path.join(tmp, "deps/acme_matched"))
    install(:acme_matched, matched)

    PluginResults.write!(
      matched,
      file(matched, [result(:success, :passed, 31), result(:invalid, :not_run)], @newer)
    )

    changed = plugin(Path.join(tmp, "deps/acme_changed"))
    install(:acme_changed, changed)
    PluginResults.write!(changed, %{file(changed) | plugin: "acme.changed"})
    File.write!(Path.join(changed, "lib/acme.ex"), "defmodule Acme do\n  def one, do: 2\nend\n")

    install(:acme_none, plugin(Path.join(tmp, "deps/acme_none")))

    other = plugin(Path.join(tmp, "deps/acme_other"))
    install(:acme_other, other)
    PluginResults.write!(other, file(other))

    catalog = %Catalog{
      plugins: %{
        "acme.dep" => :acme_matched,
        "acme.changed" => :acme_changed,
        "acme.none" => :acme_none,
        "acme.other" => :acme_other,
        "acme.here" => :acme_here,
        "acme.missing" => :acme_not_loaded
      }
    }

    {plugins, results} = PluginResults.shipped(catalog, root)

    assert Map.new(plugins, &{&1.id, {&1.state, &1.goodbase_commit}}) == %{
             "acme.dep" => {:matched, @newer},
             "acme.changed" => {:out_of_date, @commit},
             "acme.none" => {:none, nil},
             # Its file names acme.dep, so it isn't acme.other's.
             "acme.other" => {:invalid, nil},
             "acme.here" => {:in_umbrella, nil},
             "acme.missing" => {:invalid, nil}
           }

    # Each records its installed code's fingerprint, as the tests saw it.
    prints = Map.new(plugins, &{&1.id, &1.fingerprint})
    assert prints["acme.dep"] == PluginResults.fingerprint(matched)
    assert prints["acme.changed"] == PluginResults.fingerprint(changed)
    assert prints["acme.here"] == PluginResults.fingerprint(Path.join(root, "apps/acme_here"))

    # Only matching results come in, marked as the plugin's; untested outcomes stay out.
    assert Enum.sort_by(results, & &1.outcome) == [
             %{result(:invalid, :not_run) | plugin: "acme.dep", goodbase_commit: @newer},
             %{result(:success, :passed, 31) | plugin: "acme.dep", goodbase_commit: @newer}
           ]

    # The product's own result replaces the plugin's, even when it fails.
    own = result(:success, :failed, 50)

    path =
      Results.write!(tmp, Map.merge(run([own | results]), %{partial: false, plugins: plugins}))

    {:ok, read} = Results.read(tmp, @commit)

    assert Results.outcome(read, @unit.id, :success) ==
             %{status: :failed, queries: 50, budget: 40, plugin: nil, goodbase_commit: nil}

    assert %{status: :skipped, plugin: "acme.dep", goodbase_commit: @newer} =
             Results.outcome(read, @unit.id, :invalid)

    assert %{state: :out_of_date} = Results.plugin(read, "acme.changed")

    # The deploy ships the file as it is: a format 1, full run of its commit.
    assert %{"format" => 1, "commit" => @commit, "partial" => false} =
             path |> File.read!() |> Jason.decode!()
  end
end

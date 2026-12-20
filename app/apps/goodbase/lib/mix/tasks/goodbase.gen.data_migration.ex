defmodule Mix.Tasks.Goodbase.Gen.DataMigration do
  @shortdoc "Generates a versioned data migration and test in a downstream app"
  @moduledoc """
  Run `mix goodbase.gen.data_migration backfill_contact_names` inside a
  downstream app or pass `--app my_app` from the umbrella. The task prints
  registration instructions and never changes configuration.
  """
  use Mix.Task

  @name ~r/\A[a-z][a-z0-9]*(?:_[a-z0-9]+)*\z/

  defp upstream_apps do
    Application.get_env(:goodbase, :upstream_apps, [:goodbase, :goodbase_web])
    |> Enum.map(&Atom.to_string/1)
  end

  @impl true
  @spec run([String.t()]) :: :ok
  def run(args) do
    case OptionParser.parse(args, strict: [app: :string]) do
      {opts, [name], []} -> generate!(opts[:app], name)
      _ -> Mix.raise("Usage: mix goodbase.gen.data_migration name [--app my_app]")
    end
  end

  defp downstream!(target, name) do
    root = if target, do: Path.expand("apps/#{target}"), else: File.cwd!()
    app = Path.basename(root)

    unless app =~ @name and name =~ @name and app not in upstream_apps() and
             (is_nil(target) or app == target) and Path.basename(Path.dirname(root)) == "apps" and
             File.regular?(Path.join(root, "mix.exs")) do
      Mix.raise("Expected a snake_case name and a downstream app under apps/")
    end

    {root, app}
  end

  defp generate!(target, name) do
    {root, app} = downstream!(target, name)
    version = System.system_time(:microsecond)
    module = "#{Macro.camelize(app)}.DataMigrations.#{Macro.camelize(name)}V#{version}"
    relative = "#{app}/data_migrations/#{name}"
    source = Path.join(root, "lib/#{relative}.ex")
    test = Path.join(root, "test/#{relative}_test.exs")

    if File.exists?(source) or File.exists?(test),
      do: Mix.raise("Migration or test already exists")

    write!(source, """
    defmodule #{module} do
      use GoodBase.DataMigration, owner: "#{app}", version: #{version}

      @impl true
      def run_batch(_context, _cursor, _limit) do
        {:done, 0}
      end
    end
    """)

    write!(test, """
    defmodule #{module}Test do
      use ExUnit.Case, async: true

      test "finishes an empty batch" do
        assert {:done, 0} = #{module}.run_batch(%{}, nil, 500)
      end
    end
    """)

    Mix.shell().info("""
    Register in config/user_app.exs:
    config :goodbase, :extra_data_migrations, #{app}_#{name}: {"#{app}", #{module}}
    """)
  end

  defp write!(path, contents) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, contents, [:exclusive])
  end
end

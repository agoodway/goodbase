defmodule Mix.Tasks.Goodbase.Search.Gen.Migration do
  @shortdoc "Generates a reviewable tracking migration for automatic resources"
  @moduledoc """
  Writes an Ecto migration with the trigger SQL for registered automatic
  resources (or the given keys) into your app's migrations:

      mix goodbase.search.gen.migration --path apps/my_app/priv/repo/migrations [products ...]

  Review the watched columns and dependencies, then run `mix ecto.migrate`
  and `mix goodbase.search.check`. Run in a development checkout.
  """
  use Mix.Task
  alias GoodBase.Search.Indexing.Target
  alias GoodBase.Search.Maintenance

  @impl true
  def run(args) do
    {opts, keys, _} = OptionParser.parse(args, strict: [path: :string])
    path = opts[:path] || Mix.raise("pass --path to your app's priv/repo/migrations")
    Mix.Task.run("compile")
    Mix.Task.run("loadpaths")
    Mix.Task.run("app.config")

    targets =
      for %{kind: :resource, index: %{track: :automatic}} = target <- Target.registered(),
          keys == [] or target.key in keys,
          do: target

    if targets == [], do: Mix.raise("no automatic resources selected")

    File.mkdir_p!(path)
    timestamp = next_version(path, DateTime.utc_now())
    name = "search_tracking_#{timestamp}"
    file = Path.join(path, "#{timestamp}_#{name}.exs")
    File.write!(file, migration(Macro.camelize(name), targets), [:exclusive])
    Mix.shell().info("created #{file}")
  end

  defp next_version(path, time) do
    version = Calendar.strftime(time, "%Y%m%d%H%M%S")

    if Path.wildcard(Path.join(path, "#{version}_*.exs")) == [],
      do: version,
      else: next_version(path, DateTime.add(time, 1, :second))
  end

  defp migration(name, targets) do
    sections =
      Enum.map(targets, fn target ->
        sql = Maintenance.tracking_sql(target.module)
        index = target.index

        deps =
          Enum.map_join(
            index.dependencies,
            "; ",
            &"#{&1.name} (#{&1.cardinality}) watches #{inspect(&1.fields)}"
          )

        {"""
             # #{target.key}: table #{index.table}, watched #{inspect(index.watch)}
             # dependencies: #{if deps == "", do: "none", else: deps}
         """ <> Enum.map_join(sql.up, "\n", &"    execute #{inspect(&1)}"),
         Enum.map_join(sql.down, "\n", &"    execute #{inspect(&1)}")}
      end)

    """
    defmodule GoodBase.Repo.Migrations.#{name} do
      use Ecto.Migration

      def up do
    #{Enum.map_join(sections, "\n\n", &elem(&1, 0))}
      end

      def down do
    #{Enum.map_join(Enum.reverse(sections), "\n\n", &elem(&1, 1))}
      end
    end
    """
  end
end

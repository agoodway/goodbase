defmodule GoodBase.Plugins.History do
  @moduledoc "Reads migration history as data. Only the Ecto migrator executes wrappers."
  alias GoodBase.Plugins.{Catalog, Manifest}
  import GoodBase.Plugins.Manifest, only: [validate!: 2]
  @marker "# goodbase-plugin "

  @doc "Validates global identities, exact wrapper bytes and packaged SQL."
  def check!(catalog, paths, owners, generate \\ nil) do
    packages = Map.values(catalog.by_id) ++ catalog.retained
    records = Map.new(for p <- packages, p.schema, do: {p.id, p})

    files =
      for path <- paths,
          file <- Path.wildcard(Path.join(path, "**/*.exs")),
          row = read(file),
          do: row

    wrappers = Enum.filter(files, & &1.metadata)

    Enum.each(
      wrappers,
      &validate!(Map.has_key?(records, &1.metadata["id"]), "orphan wrapper #{&1.file}")
    )

    chains =
      Map.new(records, fn {id, p} ->
        dir = owners[p.owner]
        validate!(dir in paths and is_binary(dir), "#{id}.owner migration path")
        steps = for n <- 1..p.schema.target, do: step(p, n)

        existing =
          wrappers |> Enum.filter(&(&1.metadata["id"] == id)) |> Enum.sort_by(& &1.version)

        generating = is_binary(generate) and Map.has_key?(catalog.by_id, id)

        validate!(
          length(existing) <= length(steps) and
            (generating or length(existing) == length(steps)),
          "#{id}.history length"
        )

        Enum.zip_with(existing, steps, fn file, step ->
          expected = render(step, dir, file.version)

          validate!(
            expected.file == file.file and expected.body == file.body,
            "#{id}.history #{file.file}"
          )
        end)

        {id, %{plugin: p, dir: dir, steps: steps, versions: Enum.map(existing, & &1.version)}}
      end)

    validate_identities!(generate, packages, files)

    fingerprint =
      Catalog.digest(%{
        "plugins" => Catalog.public(catalog),
        "records" => identities(packages),
        "history" => Enum.sort_by(Enum.map(wrappers, & &1.metadata), & &1["timestamp"])
      })

    %{chains: chains, files: files, fingerprint: fingerprint}
  end

  defp validate_identities!(:release, [], _files), do: :ok
  defp validate_identities!(_, _, files), do: unique!(files)

  defp identities(packages) do
    packages
    |> Enum.sort_by(& &1.id)
    |> Enum.map(fn p ->
      Map.new(
        [:app, :id, :owner, :entry, :adapter, :migration],
        &{Atom.to_string(&1), to_string(p[&1])}
      )
      |> Map.put("manifest", p[:manifest])
    end)
  end

  defp unique!(files) do
    for field <- [:version, :name, :module] do
      Manifest.unique!(Enum.reject(Enum.map(files, & &1[field]), &is_nil/1), "migration #{field}")
    end
  end

  defp read(file) do
    case Regex.run(~r/\A(\d+)_(.+)\.exs\z/, Path.basename(file)) do
      [_, v, name] ->
        body = File.read!(file)

        module =
          case Regex.run(~r/^\s*defmodule\s+([\w.]+)/m, body) do
            [_, m] -> m
            _ -> nil
          end

        metadata =
          case String.split(body, "\n", parts: 2) do
            [@marker <> json, _] ->
              Jason.decode!(json)

            _ ->
              validate!(
                not String.starts_with?(name, "goodbase_plugin_"),
                "missing wrapper metadata"
              )

              nil
          end

        %{
          version: String.to_integer(v),
          file: file,
          name: name,
          module: module,
          metadata: metadata,
          body: body
        }

      _ ->
        nil
    end
  end

  defp step(p, n) do
    tag = "v" <> String.pad_leading(to_string(n), 2, "0")

    hashes =
      for direction <- ~w(up down), into: %{} do
        path =
          Application.app_dir(p.app, "priv/plugin/sql/versions/#{tag}/#{tag}_#{direction}.sql")

        bytes = File.read!(path)
        validate!(String.trim(bytes) != "", "#{p.id}.#{tag}.#{direction}")
        {direction, Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)}
      end

    %{plugin: p, to: n, hashes: hashes, tag: tag}
  end

  @doc "Creates all missing steps exclusively after checking the whole plan."
  def generate!(plan, id) do
    chain = Map.fetch!(plan.chains, id)
    last = Enum.max([0 | Enum.map(plan.files, & &1.version)])
    first = next_time(last)

    rows =
      chain.steps
      |> Enum.drop(length(chain.versions))
      |> Enum.with_index(fn step, i ->
        render(step, chain.dir, timestamp(NaiveDateTime.add(first, i)))
      end)

    unique!(plan.files ++ rows)
    File.mkdir_p!(chain.dir)

    for row <- rows do
      File.write!(row.file, row.body, [:exclusive])
      row.file
    end
  end

  defp timestamp(time), do: Calendar.strftime(time, "%Y%m%d%H%M%S") |> String.to_integer()

  defp next_time(last) do
    now = NaiveDateTime.utc_now(:second)

    if timestamp(now) > last do
      now
    else
      <<y::binary-size(4), m::binary-size(2), d::binary-size(2), h::binary-size(2),
        min::binary-size(2), s::binary-size(2)>> = Integer.to_string(last)

      NaiveDateTime.from_iso8601!("#{y}-#{m}-#{d}T#{h}:#{min}:#{s}") |> NaiveDateTime.add(1)
    end
  end

  defp render(%{plugin: p, to: n} = step, dir, v) do
    validate!(v in 10_000_000_000_000..99_999_999_999_999, "migration timestamp")
    prefix = p.schema.prefix
    label = p.schema.label
    migration = inspect(p.migration)
    slug = String.replace(p.id, ".", "_")

    identity =
      if String.contains?(p.id, "_"),
        do: slug <> "_" <> String.slice(Catalog.digest(p.id), 0, 16),
        else: slug

    name = "goodbase_plugin_" <> identity <> "_" <> step.tag
    module = Macro.camelize(to_string(p.owner)) <> ".Repo.Migrations." <> Macro.camelize(name)
    file = Path.join(dir, "#{v}_#{name}.exs")

    metadata = [
      id: p.id,
      app: p.app,
      owner: p.owner,
      module: migration,
      prefix: prefix,
      timestamp: v,
      from: n - 1,
      to: n,
      up: step.hashes["up"],
      down: step.hashes["down"]
    ]

    json = Jason.encode!(Jason.OrderedObject.new(metadata))

    body = """
    #{@marker}#{json}
    defmodule #{module} do
      use Ecto.Migration

      def up do
        GoodBase.Plugins.Schema.assert_global!(prefix())
        GoodBase.Plugins.Schema.assert_version!(repo(), "#{prefix}", "#{label}", #{n - 1})
        #{migration}.up(prefix: "#{prefix}", version: #{n})
        flush()
        GoodBase.Plugins.Schema.assert_version!(repo(), "#{prefix}", "#{label}", #{n})
      end

      def down do
        GoodBase.Plugins.Schema.assert_global!(prefix())
        GoodBase.Plugins.Schema.assert_version!(repo(), "#{prefix}", "#{label}", #{n})
        #{migration}.down(prefix: "#{prefix}", version: #{n - 1})
        flush()
        GoodBase.Plugins.Schema.assert_version!(repo(), "#{prefix}", "#{label}", #{n - 1})
      end
    end
    """

    %{file: file, body: body, module: module, name: name, version: v}
  end
end

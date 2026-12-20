{names, compile_only} =
  case System.argv() do
    [app, "compile"] -> {[app], true}
    [_ | _] = apps -> {apps, false}
  end

# Reject duplicate ownership before the first DDL statement.
paths = GoodBase.Release.migration_paths(GoodBase.Repo)

versions =
  for dir <- paths, path <- Path.wildcard(Path.join(dir, "*.exs")) do
    {version, _} = Integer.parse(Path.basename(path))
    version
  end

true = Enum.uniq(versions) == versions

for name <- names do
  dep = Enum.find(Mix.Dep.cached(), &(Atom.to_string(&1.app) == name))
  Mix.SCM.Git = dep.scm
  :prod = Keyword.get(dep.opts, :env, :prod)
  {:git, "file://" <> _, sha, _} = Mix.Dep.Lock.read()[dep.app]
  {head, 0} = System.cmd("git", ["-C", "deps/#{name}", "rev-parse", "HEAD"])
  true = sha == String.trim(head)
  false = File.exists?("apps/#{name}")
  true = Application.spec(dep.app, :mod) in [nil, []]
  ebin = Path.join([Mix.Project.build_path(), "lib", name, "ebin"])
  source = Path.expand("deps/#{name}/lib") <> "/"
  [_ | _] = modules = Application.spec(dep.app, :modules)

  for module <- modules do
    beam = :code.which(module) |> to_string()
    true = Path.dirname(beam) == ebin

    {:ok, {^module, [compile_info: info]}} =
      :beam_lib.chunks(String.to_charlist(beam), [:compile_info])

    # Macro-generated modules report the defining dependency as their source.
    file = to_string(info[:source])

    generated =
      String.ends_with?(file, [
        "/deps/nimble_csv/lib/nimble_csv.ex",
        "/deps/postgrex/lib/postgrex/type_module.ex"
      ])

    true = generated or String.starts_with?(file, source)
  end

  for path <- Path.wildcard("deps/#{name}/lib/mix/tasks/**/*.ex"),
      [_, task] <- Regex.scan(~r/defmodule Mix.Tasks\.([\w.]+)/, File.read!(path)) do
    mod = Module.safe_concat([Mix.Tasks, task])
    true = mod in modules and Code.ensure_loaded?(mod)
    true = function_exported?(mod, :run, 1)
  end

  owner = Application.app_dir(dep.app, "priv/repo/migrations")
  if not compile_only and File.dir?(owner), do: true = owner in paths
end

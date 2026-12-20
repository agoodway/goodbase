defmodule GoodBase.Runtime.BuildManifest.Compiler do
  @moduledoc false
  alias Mix.Compilers.Elixir, as: ElixirCompiler

  # Read Mix's compiler evidence only while building Runtime. Never pair an
  # old beam with whatever source happens to be present at VM startup.
  @doc "Returns the build ID and trusted source records, or no identity if verification fails."
  def collect(build, root, apps) do
    entries = Enum.flat_map(apps, &entries(build, root, &1))

    manifest =
      for {module, record, true} <- entries,
          into: %{},
          do: {module, record}

    if map_size(manifest) > 0 do
      digest =
        :crypto.hash(:sha256, :erlang.term_to_binary(Enum.sort(entries), [:deterministic]))

      id = "build_" <> Base.encode16(binary_part(digest, 0, 16), case: :lower)
      {id, manifest}
    else
      {nil, %{}}
    end
  rescue
    _ -> {nil, %{}}
  end

  defp entries(build, root, app) do
    dir = Path.join([build, "lib", Atom.to_string(app)])

    {modules, sources} =
      ElixirCompiler.read_manifest(Path.join(dir, ".mix/compile.elixir"))

    true = map_size(modules) in 1..2048

    records =
      for {module, {:module, _, ["lib/" <> _ = file], _, _, _}} <- modules,
          String.ends_with?(file, ".ex") do
        path = "app/apps/#{app}/#{file}"
        directory = Map.fetch!(root, app)
        absolute = Path.join(directory, file)
        bytes = read_artifact(directory, file)
        source = Map.fetch!(sources, file)
        :source = elem(source, 0)
        digest = elem(source, 3)
        true = digest == :crypto.hash(:blake2b, bytes)
        beam = read_artifact(Path.join(dir, "ebin"), "#{module}.beam")

        {:ok, {^module, [compile_info: info, imports: imports]}} =
          :beam_lib.chunks(beam, [:compile_info, :imports])

        ^absolute = List.to_string(info[:source])

        record = %{
          path: path,
          source_sha256: :crypto.hash(:sha256, bytes),
          beam_sha256: :crypto.hash(:sha256, beam)
        }

        eligible =
          String.starts_with?(path, "app/apps/goodbase_web/lib/goodbase_web/live/") or
            Enum.any?(imports, &match?({GoodBase.Repo, _, _}, &1))

        {module, record, eligible}
      end

    [_ | _] = records
  end

  # Only read compiler entries that resolve unchanged beneath the selected app.
  # sobelow_skip ["Traversal.FileModule"]
  defp read_artifact(directory, relative) do
    {:ok, ^relative} = Path.safe_relative(relative, directory)
    path = Path.join(directory, relative)
    {:ok, %{type: :regular, size: size}} = File.lstat(path)
    true = size <= 8_388_608
    File.read!(path)
  end
end

defmodule GoodBase.Runtime.BuildManifest do
  @moduledoc "Compile-time evidence from the host's Core and Web artifacts."
  alias GoodBase.Runtime.Local

  @apps [:goodbase, :goodbase_web]
  @build Mix.Project.build_path()
  for app <- @apps do
    @external_resource Path.join([@build, "lib", Atom.to_string(app), ".mix/compile.elixir"])
  end

  @roots Map.new(
           [
             {:goodbase, GoodBase.Repo, "/lib/goodbase/repo.ex"},
             {:goodbase_web, GoodBaseWeb, "/lib/goodbase_web.ex"}
           ],
           fn {app, module, suffix} ->
             source = to_string(module.module_info(:compile)[:source])
             true = String.ends_with?(source, suffix)
             {app, String.replace_suffix(source, suffix, "")}
           end
         )
  @snapshot GoodBase.Runtime.BuildManifest.Compiler.collect(@build, @roots, @apps)

  @doc "Physical project directories keyed by the trusted host application."
  def roots, do: @roots

  @doc "Build fingerprint and private records for local hosts only."
  @spec snapshot() :: {String.t() | nil, map()}
  def snapshot, do: if(Local.build?(), do: @snapshot, else: {nil, %{}})
end

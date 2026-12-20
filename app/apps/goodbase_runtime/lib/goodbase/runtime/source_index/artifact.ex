defmodule GoodBase.Runtime.SourceIndex.Artifact do
  @moduledoc "Bounded, off-emitter reads of local Mix artifacts and their compiled source files."

  alias GoodBase.Runtime.SourceIndex
  alias GoodBase.Runtime.SourceIndex.Annotations

  @max_bytes 2 * 1024 * 1024
  @timeout 100

  @doc "Reads one module in isolation, returning only fixed failure reasons."
  @spec read(SourceIndex.t(), atom(), module()) :: {:ok, SourceIndex.entry()} | {:error, atom()}
  def read(index, app, module) do
    beam = Path.join([index.build_root, "lib", Atom.to_string(app), "ebin", "#{module}.beam"])
    root = index.repo_root
    record = Map.fetch(index.manifest, module)

    {pid, ref} =
      spawn_monitor(fn ->
        result = resolve(app, module, beam, root, record)
        exit({:result, result})
      end)

    receive do
      {:DOWN, ^ref, :process, ^pid, {:result, result}} -> result
      {:DOWN, ^ref, :process, ^pid, _} -> {:error, :artifact_unavailable}
    after
      @timeout ->
        Process.exit(pid, :kill)
        Process.demonitor(ref, [:flush])
        {:error, :lookup_timeout}
    end
  end

  @doc "Reads the VM's opaque loaded-code MD5 without invoking the target module."
  @spec code_id(module()) :: binary() | nil
  def code_id(module) do
    "code_" <> Base.encode16(:erlang.get_module_info(module, :md5), case: :lower)
  rescue
    ArgumentError -> nil
  end

  defp resolve(app, module, beam, root, record) do
    expected = String.to_charlist(beam)

    with {:file, ^expected} <- :code.is_loaded(module),
         {:ok, binary, mtime} <- read_file(beam),
         {:ok, {^module, digest}} <- :beam_lib.md5(binary),
         id = "code_" <> Base.encode16(digest, case: :lower),
         ^id <- code_id(module) do
      exports = :erlang.get_module_info(module, :exports)
      source = source(module, binary, mtime, {root, app}, record)

      if code_id(module) == id do
        {:ok, %{app: app, module: module, code_id: id, exports: exports, source: source}}
      else
        {:error, :code_changed}
      end
    else
      false -> {:error, :not_loaded}
      {:file, _} -> {:error, :untrusted_artifact}
      {:error, _} = error -> error
      _ -> {:error, :artifact_mismatch}
    end
  catch
    _, _ -> {:error, :artifact_unavailable}
  end

  defp source(module, beam, mtime, {root, app}, record) do
    with {:ok, {^module, [compile_info: info]}} <- :beam_lib.chunks(beam, [:compile_info]),
         file when is_list(file) <- info[:source],
         ^file <- :erlang.get_module_info(module, :compile)[:source],
         absolute = List.to_string(file),
         {:ok, path, relative} <- source_path(root, app, absolute),
         {:ok, bytes, modified} <- read_file(absolute),
         hashes = %{path: path, beam_sha256: sha(beam), source_sha256: sha(bytes)},
         {:ok, workspace} <- freshness(record, hashes, modified, mtime),
         {:ok, annotations} <- Annotations.extract(beam, module, absolute, relative) do
      files = Enum.flat_map([absolute, path, relative], &[&1, String.to_charlist(&1)])

      {:ok,
       Map.merge(annotations, %{
         path: path,
         files: files,
         workspace: workspace,
         fingerprint: sha([hashes.beam_sha256, hashes.source_sha256])
       })}
    else
      {:error, _} = error -> error
      _ -> {:error, :source_unavailable}
    end
  end

  defp freshness({:ok, hashes}, hashes, _, _), do: {:ok, :verified}

  defp freshness(:error, _, modified, built) when modified <= built,
    do: {:ok, :workspace_unverified}

  defp freshness(_, _, _, _), do: {:error, :source_stale}

  defp sha(bytes), do: :crypto.hash(:sha256, bytes)

  defp source_path(root, app, file) do
    base = "app/apps/#{app}/"
    directory = if is_map(root), do: Map.get(root, app), else: Path.join(root, base)

    with dir when is_binary(dir) <- directory,
         prefix = dir <> "/",
         true <- String.starts_with?(file, prefix),
         "lib/" <> _ = relative <- String.replace_prefix(file, prefix, ""),
         path = base <> relative,
         true <- byte_size(path) <= 256 and Regex.match?(~r/\A[a-zA-Z0-9_.\/-]+\.ex\z/, path) do
      {:ok, path, relative}
    else
      _ -> {:error, :untrusted_source}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp read_file(path) do
    with true <- Path.type(path) == :absolute and Path.expand(path) == path,
         true <- directories?(Path.dirname(path)),
         {:ok, %{type: :regular, size: size, mtime: mtime}} when size <= @max_bytes <-
           File.lstat(path, time: :posix),
         {:ok, data} when is_binary(data) and byte_size(data) == size <-
           File.open(path, [:read, :binary, :raw], &IO.binread(&1, @max_bytes + 1)) do
      {:ok, data, mtime}
    else
      _ -> {:error, :unsafe_file}
    end
  end

  defp directories?("/"), do: true

  defp directories?(path) do
    directories?(Path.dirname(path)) and match?({:ok, %{type: :directory}}, File.lstat(path))
  end
end

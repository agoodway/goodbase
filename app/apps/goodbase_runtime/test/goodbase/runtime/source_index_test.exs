defmodule GoodBase.Runtime.SourceIndexTest do
  use ExUnit.Case, async: false

  alias GoodBase.Runtime.Diagnostics.Enrichment.Sources
  alias GoodBase.Runtime.SourceIndex

  @app :runtime_index_sample
  @module_name "RuntimeIndexSample"
  @path "app/apps/runtime_index_sample/lib/sample.ex"
  @source """
  defmodule RuntimeIndexSample do
    def handle_event("one", _, socket), do: socket
    def handle_event("save", attrs, _) do
      Map.fetch!(attrs, :key)
    end
    def handle_event("duplicate", %{}, socket), do: socket
    def handle_event("duplicate", _, socket), do: socket
    def render(assigns), do: assigns
    def default(value \\\\ 1), do: value
    def pair(left, right \\\\ 2), do: {left, right}
    @file "other.ex"
    def other, do: :ok
    @compile :debug_info
  end
  """

  setup context do
    root =
      Path.join(tmp_dir(), "gb-index-#{Base.url_encode64(:crypto.strong_rand_bytes(12))}")

    source = Path.join(root, @path)
    build = Path.join(root, "build")
    beam = Path.join(build, "lib/#{@app}/ebin/Elixir.#{@module_name}.beam")

    on_exit(fn ->
      unload()
      :application.unload(@app)
      File.rm_rf!(root)
    end)

    :ok = :application.load({:application, @app, [modules: [RuntimeIndexSample]]})
    File.mkdir_p!(Path.dirname(source))
    File.mkdir_p!(Path.dirname(beam))
    contents = if context[:many_sites], do: many_sites(), else: @source
    File.write!(source, contents)
    [{RuntimeIndexSample, bytes}] = Code.compile_file(source)
    unload()
    File.write!(beam, bytes)
    load(beam, bytes)

    record = %{path: @path, beam_sha256: sha(bytes), source_sha256: sha(contents)}

    opts = [
      repo_root: root,
      build_root: build,
      selected_apps: [@app],
      trusted_apps: [@app],
      manifest: %{RuntimeIndexSample => record}
    ]

    %{index: SourceIndex.new(opts), opts: opts, source: source, beam: beam, bytes: bytes}
  end

  test "requires both selected and trusted membership, with no name-to-atom conversion", %{
    opts: opts
  } do
    for option <- [:trusted_apps, :selected_apps] do
      index = SourceIndex.new(Keyword.delete(opts, option))
      assert {:error, :unknown_module} = SourceIndex.lookup(index, @module_name)
    end

    index = SourceIndex.new(opts)

    for name <- [
          File,
          "File",
          "Elixir.RuntimeIndexSample",
          <<255>>,
          "*",
          String.duplicate("A", 257)
        ] do
      assert {:error, :unknown_module} = SourceIndex.lookup(index, name)
    end

    names = Enum.map(1..10_000, &"RuntimeIndexMissing#{&1}")
    reject_all(index, ["Warmup"])
    count = :erlang.system_info(:atom_count)
    reject_all(index, names)
    assert :erlang.system_info(:atom_count) == count
  end

  test "never autoloads a listed module even when available on the code path", ctx do
    unload()
    dir = String.to_charlist(Path.dirname(ctx.beam))
    true = :code.add_patha(dir)
    on_exit(fn -> :code.del_path(dir) end)
    assert {:error, :not_loaded} = SourceIndex.lookup(ctx.index, @module_name)
    refute :code.is_loaded(RuntimeIndexSample)
  end

  test "startup prepares lazy modules only when the trusted manifest lists them", ctx do
    unload()
    dir = String.to_charlist(Path.dirname(ctx.beam))
    true = :code.add_patha(dir)
    on_exit(fn -> :code.del_path(dir) end)

    assert Sources.prepare_manifest(%{ctx.index | manifest: %{}}) == %{}
    refute :code.is_loaded(RuntimeIndexSample)

    assert %{RuntimeIndexSample => %{source: {:ok, %{workspace: :verified}}}} =
             Sources.prepare_manifest(ctx.index)
  end

  test "keeps the function origin distinct from a verified literal clause", ctx do
    entry = lookup(ctx.index)
    assert entry.app == @app
    assert {:handle_event, 3} in entry.exports
    assert SourceIndex.current?(entry)
    assert {:ok, %{line: 2, kind: :definition}} = SourceIndex.definition(entry, :handle_event, 3)
    assert {:ok, %{line: 3} = save} = SourceIndex.callback(entry, "save")
    assert {:ok, %{line: 8}} = SourceIndex.callback(entry, :render)
    assert {:error, _} = SourceIndex.callback(entry, "duplicate")
    assert {:error, _} = SourceIndex.callback(entry, "unknown")
    assert {:error, _} = SourceIndex.definition(entry, :default, 0)
    assert {:ok, %{line: 9}} = SourceIndex.definition(entry, :default, 1)
    assert {:error, _} = SourceIndex.definition(entry, :pair, 1)
    assert {:ok, %{line: 10}} = SourceIndex.definition(entry, :pair, 2)
    assert {:error, _} = SourceIndex.definition(entry, :other, 0)

    assert {:ok, %{kind: :definition, path: @path, line: 3, workspace: :verified} = public} =
             SourceIndex.verify(ctx.index, save)

    assert map_size(public) == 4
  end

  @tag many_sites: true
  test "one artifact supports 64 distinct sites, with overflow and repeated events explicit",
       ctx do
    entry = lookup(ctx.index)
    cache = Sources.new(%{RuntimeIndexSample => entry})
    {:ok, source} = entry.source
    calls = for {{:many, 1}, line} <- source.calls, do: line
    lines = Enum.sort(calls)
    assert length(lines) == 65

    ids =
      Enum.with_index(lines ++ [hd(lines)], fn line, index ->
        id = "query-#{index}"
        frame = {RuntimeIndexSample, :many, 1, [file: ~c"lib/sample.ex", line: line]}
        event = %{"kind" => "db.query", "event_id" => id, "mono_us" => 0}
        Sources.capture(cache, event, [frame])
        id
      end)

    locations = Sources.resolve(cache, ctx.index, ids)
    assert Enum.map(Enum.take(ids, 64), &locations[&1]["line"]) == Enum.take(lines, 64)
    assert locations["query-64"] == "source_limit"
    assert locations["query-65"] == locations["query-0"]

    File.write!(ctx.source, "edited")

    assert %{"query-0" => "source_stale", "query-64" => "source_stale"} =
             Sources.resolve(cache, ctx.index, ["query-0", "query-64"])
  end

  test "failed lookups consume module slots and each hint must match the current artifact", ctx do
    {:ok, hint} = SourceIndex.callback(lookup(ctx.index), "save")

    unknown =
      for module <- [A, B, C, D, E, F, G, H], do: %{hint | mfa: {module, :handle_event, 3}}

    limited = SourceIndex.verify_many(ctx.index, unknown ++ [hint])
    assert map_size(limited) == 8
    refute Map.has_key?(limited, hint)

    invalid = [%{hint | line: 4}, %{hint | fingerprint: "changed"}, %{hint | code_id: "old"}]
    results = SourceIndex.verify_many(ctx.index, [hint] ++ unknown ++ invalid)
    assert {:ok, %{line: 3}} = results[hint]
    assert Enum.all?(invalid, &(results[&1] == {:error, :source_stale}))
    refute Map.has_key?(results, List.last(unknown))
  end

  test "requires build proof for diagnostics and labels an unverified compiled definition", ctx do
    index = SourceIndex.new(Keyword.delete(ctx.opts, :manifest))
    entry = lookup(index)

    assert {:ok, %{kind: :compiled_definition, workspace: :workspace_unverified, line: 2} = hint} =
             SourceIndex.definition(entry, :handle_event, 3)

    assert {:error, _} = SourceIndex.callback(entry, "save")
    assert {:error, _} = SourceIndex.callsite(%{RuntimeIndexSample => entry}, [frame()])
    assert {:ok, _} = SourceIndex.verify(index, hint)
    File.write!(ctx.source, "dirty")
    assert {:error, :source_stale} = SourceIndex.verify(index, hint)
    File.touch!(ctx.source, System.os_time(:second) + 60)
    assert {:error, :source_stale} = lookup(index).source
  end

  test "captures from memory only and revalidates before disclosing a line", ctx do
    entry = lookup(ctx.index)
    entries = %{RuntimeIndexSample => entry}
    frames = List.duplicate({File, :read!, ["secret"], []}, 23)
    assert {:error, _} = SourceIndex.callsite(entries, [:extra | frames] ++ [frame()])

    assert {:ok, %{kind: :callsite, line: 4} = hint} =
             SourceIndex.callsite(entries, frames ++ [frame()])

    assert {:ok, %{path: @path, line: 4}} = SourceIndex.verify(ctx.index, hint)
    File.rm!(ctx.source)
    File.rm!(ctx.beam)
    assert {:ok, ^hint} = SourceIndex.callsite(entries, [frame()])
    assert {:error, :source_stale} = SourceIndex.verify(ctx.index, hint)
  end

  test "skips unverified paths, arguments and mismatched functions or lines", ctx do
    entries = %{RuntimeIndexSample => lookup(ctx.index)}

    invalid = [
      put_elem(frame(), 1, :render),
      put_elem(frame(), 2, ["secret"]),
      put_elem(frame(), 3, file: ~c"lib/sample.ex", line: 2),
      put_elem(frame(), 3, file: ~c"lib/../lib/sample.ex", line: 4),
      put_elem(frame(), 3, file: ~c"/unrelated/lib/sample.ex", line: 4)
    ]

    assert {:error, _} = SourceIndex.callsite(entries, invalid)
    assert {:ok, %{line: 4}} = SourceIndex.callsite(entries, invalid ++ [frame()])
  end

  test "suppresses dirty sources even when timestamps match and rejects a changed artifact",
       ctx do
    {:ok, hint} = SourceIndex.callback(lookup(ctx.index), "save")
    old = File.stat!(ctx.source).mtime
    File.write!(ctx.source, @source <> "# secret")
    File.touch!(ctx.source, old)
    assert {:error, :source_stale} = lookup(ctx.index).source
    assert {:error, :source_stale} = SourceIndex.verify(ctx.index, hint)
    File.write!(ctx.beam, "invalid")
    assert {:error, :artifact_mismatch} = SourceIndex.lookup(ctx.index, @module_name)
  end

  test "honors artifact bounds and rejects links at both file and directory boundaries", ctx do
    File.rename!(Path.dirname(ctx.source), Path.dirname(ctx.source) <> "-outside")
    File.ln_s!(Path.dirname(ctx.source) <> "-outside", Path.dirname(ctx.source))
    assert {:error, :unsafe_file} = lookup(ctx.index).source
    File.rename!(ctx.beam, ctx.beam <> ".outside")
    File.ln_s!(ctx.beam <> ".outside", ctx.beam)
    assert {:error, :unsafe_file} = SourceIndex.lookup(ctx.index, @module_name)
    File.rm!(ctx.beam)
    File.write!(ctx.beam, :binary.copy("x", 2_097_153))
    assert {:error, :unsafe_file} = SourceIndex.lookup(ctx.index, @module_name)
  end

  test "rejects a different build root, repository and mismatched build proof", ctx do
    index = SourceIndex.new(Keyword.put(ctx.opts, :build_root, "/elsewhere"))
    assert {:error, :untrusted_artifact} = SourceIndex.lookup(index, @module_name)
    outside = SourceIndex.new(Keyword.put(ctx.opts, :repo_root, "/elsewhere"))
    assert {:error, :untrusted_source} = lookup(outside).source
    manifest = put_in(ctx.index.manifest, [RuntimeIndexSample, :beam_sha256], sha("different"))
    stale = SourceIndex.new(Keyword.put(ctx.opts, :manifest, manifest))
    assert {:error, :source_stale} = lookup(stale).source
  end

  test "a stripped debug chunk leaves loaded identity and exports usable", ctx do
    {:ok, _, chunks} = :beam_lib.all_chunks(ctx.bytes)
    {:ok, stripped} = :beam_lib.build_module(List.keydelete(chunks, ~c"Dbgi", 0))
    File.write!(ctx.beam, stripped)
    entry = lookup(SourceIndex.new(Keyword.delete(ctx.opts, :manifest)))
    assert SourceIndex.current?(entry)
    assert {:error, :debug_unavailable} = SourceIndex.definition(entry, :handle_event, 3)
  end

  test "reload invalidates captured code and a stale on-disk BEAM cannot replace it", ctx do
    entry = lookup(ctx.index)
    {:ok, hint} = SourceIndex.callback(entry, "save")
    unload()
    refute SourceIndex.current?(entry)
    [{_, changed}] = Code.compile_string(String.replace(@source, ":key", ":other"), ctx.source)
    unload()
    load(ctx.beam, changed)
    refute SourceIndex.current?(entry)
    assert {:error, :code_changed} = SourceIndex.callback(entry, "save")
    assert {:error, :artifact_mismatch} = SourceIndex.lookup(ctx.index, @module_name)
    assert {:error, :source_stale} = SourceIndex.verify(ctx.index, hint)
  end

  # SourceIndex rejects symlinked directories, and macOS links its temporary
  # directory from /var to /private/var.
  defp tmp_dir do
    {path, 0} = System.cmd("pwd", ["-P"], cd: System.tmp_dir!())
    String.trim_trailing(path, "\n")
  end

  defp many_sites do
    calls = Enum.map_join(1..65, ",\n", &"Map.fetch!(attrs, #{&1})")
    String.replace(@source, "@file", "def many(attrs), do: [#{calls}]\n  @file")
  end

  defp frame, do: {RuntimeIndexSample, :handle_event, 3, [file: ~c"lib/sample.ex", line: 4]}
  defp sha(bytes), do: :crypto.hash(:sha256, bytes)

  defp lookup(index) do
    assert {:ok, entry} = SourceIndex.lookup(index, @module_name)
    entry
  end

  defp reject_all(index, names) do
    Enum.each(names, fn name ->
      assert {:error, :unknown_module} = SourceIndex.lookup(index, name)
    end)
  end

  defp unload do
    :code.delete(RuntimeIndexSample)
    :code.purge(RuntimeIndexSample)
  end

  defp load(beam, bytes) do
    {:module, RuntimeIndexSample} =
      :code.load_binary(RuntimeIndexSample, String.to_charlist(beam), bytes)
  end
end

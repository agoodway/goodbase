defmodule GoodBase.Runtime.SourceIndex do
  @moduledoc """
  Local, immutable inventory for diagnostics and tracing.

  Build from trusted configuration and prepare individual modules with
  `lookup/2` off the emitter. Keep the prepared entries keyed by module atom.
  Only `callsite/2`, `callback/2` and `definition/3` project capture hints.
  These are private records. Run `verify/2` or `verify_many/2` at read time before disclosing a
  location, subject to the reader's path permission. Export eligibility,
  grants and trace scope belong to the caller.
  """

  alias GoodBase.Runtime.SourceIndex.Artifact

  @type t :: %__MODULE__{
          modules: map(),
          repo_root: binary() | %{atom() => binary()},
          build_root: binary(),
          manifest: map()
        }
  defstruct [:modules, :repo_root, :build_root, :manifest]

  @type entry :: %{
          app: atom(),
          module: module(),
          code_id: binary(),
          exports: [{atom(), arity()}],
          source: {:ok, map()} | {:error, atom()}
        }

  @type hint :: %{
          mfa: mfa(),
          code_id: binary(),
          fingerprint: binary(),
          kind: :compiled_definition | :definition | :callsite,
          workspace: :verified | :workspace_unverified,
          path: binary(),
          line: pos_integer()
        }

  @doc """
  Intersects selected and explicitly trusted umbrella apps. Requires absolute
  repository (or per-app source directories) and Mix build roots (e.g. /checkout and /checkout/app/_build/dev).
  An optional trusted build manifest maps module atoms to records with
  `:path` (repository relative), `:beam_sha256` and `:source_sha256` (raw bytes).
  """
  @spec new(keyword()) :: t()
  def new(opts) do
    selected = Keyword.get(opts, :selected_apps, [])

    modules =
      for app <- Keyword.get(opts, :trusted_apps, []),
          is_atom(app) and app in selected and app != :goodbase_runtime,
          module <- Application.spec(app, :modules) || [],
          "Elixir." <> name <- [Atom.to_string(module)],
          valid_name?(name),
          into: %{},
          do: {name, {app, module}}

    %__MODULE__{
      modules: modules,
      repo_root: Keyword.fetch!(opts, :repo_root),
      build_root: Keyword.fetch!(opts, :build_root),
      manifest: Keyword.get(opts, :manifest, %{})
    }
  end

  defp valid_name?(name) do
    byte_size(name) <= 256 and
      Regex.match?(~r/\A[A-Z][a-zA-Z0-9_]*(?:\.[A-Z][a-zA-Z0-9_]*)*\z/, name) and
      name != "GoodBase.Runtime" and not String.starts_with?(name, "GoodBase.Runtime.")
  end

  @doc "Resolves a canonical binary name against already loaded code and its trusted BEAM."
  @spec lookup(t(), term()) :: {:ok, entry()} | {:error, atom()}
  def lookup(index, name) when is_binary(name) and byte_size(name) <= 256 do
    with {:ok, {app, module}} <- Map.fetch(index.modules, name) do
      Artifact.read(index, app, module)
    else
      :error -> {:error, :unknown_module}
    end
  end

  def lookup(_, _), do: {:error, :unknown_module}

  @doc "Checks loaded code identity without requesting a module load."
  @spec current?(entry() | hint()) :: boolean()
  def current?(%{module: module, code_id: id}), do: Artifact.code_id(module) == id
  def current?(%{mfa: {module, _, _}, code_id: id}), do: Artifact.code_id(module) == id

  @doc "Returns the compiled function definition, independent of which clause ran."
  @spec definition(entry(), atom(), arity()) :: {:ok, hint()} | {:error, atom()}
  def definition(%{source: {:error, _} = error}, _, _), do: error

  def definition(%{source: {:ok, source}} = entry, function, arity) do
    key = {function, arity}
    kind = if source.workspace == :verified, do: :definition, else: :compiled_definition
    hint(entry, key, kind, source.definitions[key])
  end

  @doc "Resolves a unique literal handle_event/3 clause or a single render/1 definition."
  @spec callback(entry(), binary() | :render) :: {:ok, hint()} | {:error, atom()}
  def callback(%{source: {:ok, %{workspace: :verified} = source}} = entry, event) do
    key = if event == :render, do: {:render, 1}, else: {:handle_event, 3}
    hint(entry, key, :definition, Map.get(source.callbacks, event))
  end

  def callback(_, _), do: {:error, :source_unavailable}

  @doc "Selects the nearest verified project call in at most 24 supplied frames, ignoring arguments."
  @spec callsite(%{module() => entry()}, term()) :: {:ok, hint()} | {:error, atom()}
  def callsite(entries, stack), do: scan(entries, stack, 24)

  defp scan(entries, [frame | rest], remaining) when remaining > 0 do
    case frame_hint(entries, frame) do
      {:ok, _} = found -> found
      _ -> scan(entries, rest, remaining - 1)
    end
  end

  defp scan(_, _, _), do: {:error, :source_unavailable}

  defp frame_hint(entries, {module, function, arity, [file: file, line: line] ++ _})
       when is_atom(module) and is_atom(function) and arity in 0..255 and is_integer(line) and
              line > 0 do
    key = {function, arity}

    with %{module: ^module, source: {:ok, %{workspace: :verified} = source}} = entry <-
           Map.get(entries, module),
         false <- function_exported?(module, :__adapter__, 0),
         true <- file in source.files,
         owner = Map.get(source.closures, key, key),
         true <- MapSet.member?(source.calls, {owner, line}) do
      hint(entry, owner, :callsite, line)
    end
  end

  defp frame_hint(_, _), do: nil

  defp hint(%{source: {:ok, source}} = entry, {function, arity}, kind, line)
       when is_integer(line) and line > 0 do
    if current?(entry) do
      {:ok,
       %{
         mfa: {entry.module, function, arity},
         code_id: entry.code_id,
         fingerprint: source.fingerprint,
         workspace: source.workspace,
         path: source.path,
         kind: kind,
         line: line
       }}
    else
      {:error, :code_changed}
    end
  end

  defp hint(_, _, _, _), do: {:error, :source_unavailable}

  @type verification :: {:ok, map()} | {:error, :source_stale}
  @max_modules 8
  @max_locations 64

  @doc """
  Rechecks one report in priority order. At most 64 distinct hints compete for
  eight module reads. Omitted keys exhausted the budget. Failed reads consume a
  slot and mark every hint for that module stale. Nothing persists across reports.
  """
  @spec verify_many(t(), [hint()]) :: %{optional(hint()) => verification()}
  def verify_many(index, hints) do
    selected = hints |> Stream.uniq() |> Enum.take(@max_locations)
    groups = Enum.group_by(selected, &hint_module/1)

    modules = selected |> Enum.map(&hint_module/1) |> Enum.uniq() |> Enum.take(@max_modules)

    for module <- modules,
        entry = read_module(index, module),
        hint <- groups[module],
        into: %{},
        do: {hint, verify_hint(entry, hint)}
  end

  defp hint_module(%{mfa: {module, _, _}}) when is_atom(module), do: module
  defp hint_module(_), do: nil

  defp read_module(index, module) do
    case Atom.to_string(module) do
      "Elixir." <> name -> lookup(index, name)
      _ -> {:error, :unknown_module}
    end
  end

  @doc "Rechecks a private capture against the current inventory, artifact and workspace."
  @spec verify(t(), hint()) :: verification()
  def verify(index, hint), do: verify_hint(read_module(index, hint_module(hint)), hint)

  defp verify_hint(
         {:ok, %{module: module, code_id: id, source: {:ok, source}}},
         %{
           mfa: {module, function, arity},
           code_id: id,
           fingerprint: digest,
           path: path,
           workspace: workspace,
           kind: kind,
           line: line
         }
       )
       when is_integer(line) and line > 0 do
    if source.fingerprint == digest and source.path == path and source.workspace == workspace and
         valid_location?(source, {function, arity}, kind, line) do
      {:ok, %{kind: kind, workspace: workspace, path: path, line: line}}
    else
      {:error, :source_stale}
    end
  end

  defp verify_hint(_, _), do: {:error, :source_stale}

  defp valid_location?(%{workspace: :verified} = source, key, :callsite, line),
    do: MapSet.member?(source.calls, {key, line})

  defp valid_location?(%{workspace: :verified} = source, key, :definition, line) do
    source.definitions[key] == line or
      (key == {:handle_event, 3} and line in Map.values(Map.delete(source.callbacks, :render)))
  end

  defp valid_location?(
         %{workspace: :workspace_unverified} = source,
         key,
         :compiled_definition,
         line
       ),
       do: source.definitions[key] == line

  defp valid_location?(_, _, _, _), do: false
end
